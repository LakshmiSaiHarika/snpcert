# Proposal: Multi-Crew AI Agents for the sev-certify Pipeline

| | |
|---|---|
| **Status** | Draft, for discussion |
| **Branch** | `proposal/multi-crew-ai-agent` |
| **Scope** | Take a pull request from "opened" to "certified on hardware" with a team of specialized AI agents: PR triage, guest/host image builds, SNP guest launch, sev-verify, dispatch, and failure triage |

## Contents

1. [Motivation](#1-motivation)
2. [Design principles](#2-design-principles)
3. [Architecture overview](#3-architecture-overview)
4. [The crews and their agents](#4-the-crews-and-their-agents)
5. [Shared run state (the blackboard)](#5-shared-run-state-the-blackboard)
6. [Tool layer: the sev-certify MCP server](#6-tool-layer-the-sev-certify-mcp-server)
7. [Optimizations](#7-optimizations)
8. [Safety, permissions, and human gates](#8-safety-permissions-and-human-gates)
9. [Worked examples](#9-worked-examples)
10. [Runtime and framework choice](#10-runtime-and-framework-choice)
11. [Rollout plan](#11-rollout-plan)
12. [Success metrics](#12-success-metrics)
13. [Open questions](#13-open-questions)
14. [Appendix: example agent definitions](#appendix-a-example-agent-definitions)

---

## 1. Motivation

Validating a PR in sev-certify end to end takes many manual steps on several machines:

1. Work out which of the 20 images (`images/{guest,host}-<distro>-<release>`) the change affects.
2. Resolve component tags (`make versions`) and build the guest images with mkosi.
3. Work out the SNP launch options the change needs (policy bits, `host_data`, ID block, ...), then launch the guest on an SNP host and check that it boots.
4. Run `python3 -m sev_verify` against the guest `.efi` to iterate on tests.
5. Build the host image. It embeds the guest image (`modules/build/host/embed-guest-image`) and the `sev_verify` tree.
6. Start `dispatch` on the Dispatch Host, HTTP-boot the Test Server, and wait for beacon to report back and for the GitHub issue.
7. When something fails, read `journalctl` output, `qemu-error.log`, `steps.log` and the issue to find out which of the steps above broke.

Each step needs different expertise: mkosi and distro packaging, QEMU/SEV-SNP launch semantics, the sev_verify harness, and the dispatch/beacon/BMC workflow. Each also has its own failure modes. That is a good fit for **specialized agents with narrow tools and narrow context**, coordinated by a planner. One general agent with every tool and every log in context would do worse.

**Goals**

- Shorten the time from PR to a trustworthy hardware result.
- Spend scarce SNP hardware time only on changes that have already passed cheaper checks.
- Turn failures into routed, evidence-backed diagnoses instead of raw logs.
- Keep every step reproducible: an agent drives the existing `make`, `mkosi`, `sev_verify` and `dispatch` entry points and never replaces them.

**Non-goals**

- Replacing `build_qemu_command()`, the Makefile, or the GitHub workflows with LLM output.
- Letting agents certify anything on their own. Certification issues and matrix updates stay human-approved.

## 2. Design principles

1. **Deterministic spine, agentic edges.** The pipeline order (resolve, build guest, launch, verify, build host, dispatch) is a fixed DAG run by ordinary code. LLM agents act only at *judgment points*: interpreting a PR, writing or fixing configuration, choosing launch options, and diagnosing failures. A build that succeeds needs no LLM at all.
2. **Existing code is the source of truth.** The QEMU agent never hand-writes a QEMU command line. It fills in a `VMProfile` and calls `build_qemu_command()` (`sev_verify/vm_profile.py`). The mkosi agents call `make -C images <image>`, which applies `versions.env` validation and the `.tags` env file. If an option is missing, the agent proposes a code change to the canonical builder; it does not work around it.
3. **One agent, one responsibility, one toolset.** Each agent gets only the tools for its job: the guest-image agent cannot power-cycle a server, and the dispatch agent cannot edit `mkosi.conf`.
4. **Pass handles, not payloads.** Agents exchange artifact paths, hashes and log excerpts through a shared run manifest (Section 5). Whole logs and images never go into prompts.
5. **Cheapest signal first.** Static checks come before builds, builds before a QEMU smoke launch on a dev SNP host, and the smoke launch before a full HTTP-boot dispatch cycle on the Test Server.
6. **Bounded autonomy.** Every agent has a retry budget, typically two fix attempts. When the budget runs out, the agent escalates to a human with its evidence and stops retrying.

## 3. Architecture overview

```mermaid
flowchart TB
    PR[GitHub PR / label / manual trigger] --> ORCH

    subgraph CTRL[Control plane]
        ORCH[Orchestrator<br/>deterministic DAG runner]
        PLAN[Planner agent<br/>PR triage and impact analysis]
        BB[(Run manifest<br/>blackboard)]
        ORCH <--> PLAN
        ORCH <--> BB
    end

    subgraph BUILD[Build crew]
        VER[Version agent<br/>versions.env and upstream releases]
        GIMG[mkosi guest agent]
        HIMG[mkosi host agent]
    end

    subgraph LAUNCH[Launch and verify crew]
        QEMU[QEMU / SNP launch agent]
        TEST[sev-verify agent<br/>test author and runner]
    end

    subgraph HW[Hardware crew]
        DISP[Dispatch agent]
        BMC[BMC / boot agent<br/>optional]
    end

    subgraph INSIGHT[Insight crew]
        TRIAGE[Triage agent<br/>log and results analysis]
        DOCS[Docs and certification agent]
    end

    ORCH --> VER --> GIMG --> QEMU --> TEST --> HIMG --> DISP
    DISP --> BMC
    GIMG -. failure .-> TRIAGE
    QEMU -. failure .-> TRIAGE
    TEST -. failure .-> TRIAGE
    HIMG -. failure .-> TRIAGE
    DISP -. results .-> TRIAGE
    TRIAGE -. routed fix request .-> ORCH
    TRIAGE --> DOCS

    MCP[[sev-certify MCP server<br/>typed tools: make, mkosi, VMProfile,<br/>sev_verify, dispatch, gh, logs]]
    BUILD --- MCP
    LAUNCH --- MCP
    HW --- MCP
    INSIGHT --- MCP
```

**Where things run**

| Location | Runs | Notes |
|---|---|---|
| CI runner or build box | Orchestrator, Planner, Build crew, Insight crew | Needs root for mkosi and a pinned mkosi. The local system mkosi has a `cp` bug, so builds currently use `~/mkosi` v26; see [Prerequisites](#prerequisites-in-the-repo). |
| Dev SNP host | QEMU agent, sev-verify agent (inner loop) | An SNP-enabled EPYC machine running a normal OS. Runs `sev_verify` directly against the guest `.efi`, without HTTP boot. |
| Dispatch Host | Dispatch agent | Runs `dispatch-linux-x86_64` at `DISPATCH_TAG`. Needs avahi and `gh` auth. |
| Test Server | Nothing agentic | Boots the host image over HTTP. `sev-verify.service` runs and beacon reports back. |

## 4. The crews and their agents

Each agent card lists its **trigger**, **inputs**, **tools**, **output contract** and **model tier**. Model tiers follow Section 7.4.

### 4.1 Control plane

#### Orchestrator (code, not an LLM)

- A small Python state machine that runs the DAG built by the Planner. It handles parallelism, retries, timeouts, hardware leases and artifact caching (Section 7).
- It calls an agent only when a node needs judgment or a deterministic step has failed.
- It owns the run manifest (Section 5) and all writes to it.

#### Planner agent: PR triage and impact analysis

- **Trigger:** a PR is opened or updated, or a `certify` label is applied, or the run is started manually.
- **Inputs:** the PR diff, title and body, plus the path-impact rules below.
- **Tools:** `git.diff`, `images.list`, `repo.read` (read-only).
- **Output:** a `Plan`: the images to build, the certification levels and tests to run, whether a hardware run is needed, and which agents to involve.

The Planner starts from **deterministic path rules** and adds judgment only for the parts the rules cannot decide, such as "this PR adds a new SNP policy bit, so the QEMU agent is needed":

| Changed path | Impact |
|---|---|
| `images/guest-<x>/**` | Rebuild `guest-<x>` and `host-<x>`, because the host embeds the guest |
| `images/host-<x>/**` | Rebuild `host-<x>` only |
| `modules/build/common/**`, `modules/build/guest/**`, `modules/system/guest/**`, `modules/report/guest/**` | Rebuild every guest image, and so every host image |
| `modules/build/host/**`, `modules/{system,test,stop}/host/**` | Rebuild every host image; reuse the guest images |
| `sev_verify/**` | Rebuild host images, which copy `sev_verify` in through `BuildSources`; run the inner loop on the dev SNP host first |
| `sev_verify/cert_tests/<cN>/**` | As above, limited to the affected certification level(s) |
| `versions.env` | Run the Version agent first; for `SNPGUEST_TAG`, rebuild every guest and host; for `SNPHOST_TAG`/`BEACON_TAG`, rebuild every host |
| `docs/**`, `*.md` | Docs agent only; no builds (matches `paths-ignore` in `build-and-release.yml`) |

### 4.2 Build crew

#### Version agent

- **Trigger:** `versions.env` changed, or a scheduled check for new upstream releases.
- **Tools:** `make versions` / `make check-versions` (deterministic), `gh.release.view`, `web.fetch` limited to the release notes of `virtee/snphost`, `virtee/snpguest`, `AMDEPYC/beacon` and `AMDEPYC/dispatch`.
- **Job:** confirm that pinned tags exist and their assets download, which the Makefile already checks. Then read the upstream release notes for **behavior changes that affect sev-certify**. The comment above `SNPGUEST_TAG` in `versions.env` is the model case: snpguest v0.11.0 changed `--family-id`/`--image-id` from 16-char ASCII to 32-char hex, which breaks `cvm_props.py`. The agent's value is catching that kind of breakage *before* a build.
- **Output:** a compatibility report and, if needed, a routed request to the sev-verify agent, for example "update `cvm_props.py` for hex IDs".

#### mkosi guest agent

- **Trigger:** the Plan lists `guest-*` images.
- **Tools:** `images.build(image, generate_manifest)` (wraps `make -C images <image>`), `mkosi.summary`, `mkosi.cat_config`, `images.inspect` (lists kernel modules and files in the built `.efi`/initrd), and `repo.edit` limited to `images/guest-*/` and `modules/build/{common,guest}/`.
- **Job:**
  - Builds run deterministically and in parallel per image. The agent is invoked only on failure, or when the PR **adds a new OS**. In that case it writes `images/guest-<distro>-<release>/mkosi.conf` from `docs/how-to-add-new-os-images.md` and the closest existing distro.
  - **Post-build checks**, which are SEV-specific and cheap:
    - `sev-guest`, `msr`, the `vmw_vsock` modules and the `virtio_net` modules are present, since `KernelModulesExclude=.*` makes these easy to lose.
    - The vsock agent and `snpguest` binary are in the image.
    - Image size is within budget.
- **Typical fixes:** a distro package was renamed, a `KernelModulesInclude` path is wrong for the distro's kernel layout, a repository key fetch failed.
- **Output:** `{image, efi_path, sha256, tags, manifest_path?, checks}`.

#### mkosi host agent

- **Trigger:** the Plan lists `host-*` images, after the matching guest artifact is ready.
- **Tools:** the same as the guest agent, with `repo.edit` limited to `images/host-*/` and `modules/build/host/`.
- **Job:**
  - Build `host-<x>` with the **already-built and already-verified** `guest-<x>.efi` in place, so `embed-guest-image` takes its "embedding found efi" path instead of running a nested mkosi build. This saves a full guest build per host image and guarantees that the guest tested in the inner loop is the one embedded.
  - **Post-build checks:**
    - `qemu-system-x86_64` resolves; `format-qemu-binary` creates the symlink on CentOS and Rocky.
    - An SEV-capable OVMF exists at one of `DEFAULT_OVMF_CANDIDATES`.
    - `/usr/local/lib/guest-image/guest.efi` matches the guest artifact hash.
    - `sev-verify.service` and `beacon` are present.
    - Image size is within budget; the Ubuntu 26.04 `KernelModulesExclude` list exists because the image must stay under 1 GB for HTTP boot.

### 4.3 Launch and verify crew

#### QEMU / SNP launch agent

This agent turns *what a PR needs* into *a verified guest launch*.

- **Trigger:** the Plan says the PR touches launch semantics (new policy bits, `host_data`, ID block, kernel hashes, memory, vsock), adds a `scope = "guest"|"mixed"` test, or the image changed.
- **Inputs:** the guest artifact, the PR diff, the test module's `vm_profile`, and host capabilities.
- **Tools:**
  - `snphost.ok` and `snphost.show` for platform capabilities on the dev SNP host.
  - `host.facts`: CPU family/model, QEMU version, OVMF paths, and `kvm_amd` parameters such as `ciphertext_hiding_asids`.
  - `qemu.render(profile)`: a dry run that returns the argv from `build_qemu_command()` plus the `print_qemu()` output.
  - `qemu.smoke_launch(profile)`: wraps `VMProfile.vm_launch(wait_for_boot=True)` and `stop_vm`, and returns `ok`, `message`, and the `qemu-error.log`/`qemu-boot.log` tails.
  - `repo.edit` limited to `sev_verify/vm_profile.py` and test modules.
- **Job:**
  1. **Derive the `VMProfile`** from the PR. Example: a test that requires ciphertext hiding needs `policy = (1<<16)|(1<<17)|(1<<24)`, as in `cert_tests/c4_0/c4_0_0_0/ciphertext_test.py`.
  2. **Check it against the host** before launching. Is `cbitpos=51` correct for this CPU? Does this QEMU build support every `sev-snp-guest` property in use? Does the platform report the capability the policy requires?
  3. **Render, then smoke-launch** on the dev SNP host. Record the exact command, which `--debug` also writes to `qemu-command.log`.
  4. **If QEMU needs an option that `VMProfile` does not model yet,** such as a new `sev-snp-guest` property, propose a small patch to `VMProfile` and `_build_sev_snp_guest_object()`, with a unit test of the rendered argv. The agent does not bypass the builder with a hand-written command line.
  5. **Interpret launch failures.** QEMU stderr usually names the cause, for example `SNP_LAUNCH_FINISH ... 'Bad measurement'`. The agent maps it to policy, ID block/auth, firmware or OVMF problems and routes the fix.
- **Output:** `{profile, argv, rendered, smoke_launch: {ok, boot_seconds, message}, host_facts}`. A human can paste `rendered` into a shell, so the result is the same as following `docs/how-to-run-guest-manually.md`.

#### sev-verify agent: test author and runner

- **Trigger:** the PR adds or changes tests or `sev_verify` code, or the Plan asks for an inner-loop run.
- **Tools:**
  - `sev_verify.run(guest_efi, levels, debug=True, allow_host_changes=<gated>)`, which wraps `python3 -m sev_verify` with `--artifacts-dir`/`--output-dir` set per run.
  - `sev_verify.list_tests`, `results.read`.
  - `repo.edit` limited to `sev_verify/cert_tests/**`, `sev_verify/*.py` and `docs/how-to-create-new-tests.md`.
- **Job:**
  - **Author mode:** for a feature request, write the test module (`steps()`, `vm_profile`, callable handlers that return `StepHandlerResult`) and its manifest entry, following `docs/how-to-create-new-tests.md`. Set `host_changes = true` when the test changes platform state, as `snphost commit` and the `kvm_amd` reload in the ciphertext test do.
  - **Runner mode:** run the selected levels on the dev SNP host against the guest `.efi`. This is the fast inner loop, with no host image and no HTTP boot. Then summarize `results/*.json` and the per-test `steps.log`.
- **Output:** a per-test pass/fail table, artifact directory paths and, on failure, a handoff to the Triage agent.

### 4.4 Hardware crew

#### Dispatch agent

- **Trigger:** the inner loop passed and the Plan asks for a hardware certification run.
- **Tools:**
  - `dispatch.fetch(tag)`: downloads `dispatch-linux-x86_64` at `DISPATCH_TAG`, using the script in `docs/how-to-generate-certs.md`.
  - `dispatch.start(owner, repo, tag, filter)` and `dispatch.status`, which parse dispatch's per-image workflow state.
  - `release.stage`, which uploads the PR's host images to a **scratch release tag on a fork or test repo**. `devel` is not used for PR runs.
  - `gh.issue.watch`.
  - The `hw.lease` and `hw.release` locks on the Test Server.
- **Job:** serve exactly the host images from this run, using the dispatch filter argument. Wait for each image to reach the final state, watch for the result issue, and enforce the hardware lease so two PRs never compete for one server. On a timeout, collect what evidence exists, such as the last dispatch state and the beacon report if any, and hand it to Triage.
- **Output:** `{image, dispatch_state, issue_url, cert_level}` for each image.

#### BMC / boot agent (optional, phase 3)

- Only where the lab exposes Redfish or IPMI: set the one-time HTTP boot target (`http://<dispatch-ip>:8080/dispatch?foo.efi`) and power-cycle. Without BMC access a human performs this step, and the Dispatch agent waits.
- Kept separate from the Dispatch agent because it is the most dangerous capability in the system: it controls power on physical machines.

### 4.5 Insight crew

#### Triage agent

- **Trigger:** any node failure, and every hardware result.
- **Inputs (excerpts, not whole files):**
  - The tail and error lines of the mkosi build log.
  - `qemu-error.log`, `qemu-boot.log` and `guest-journal.log`.
  - `steps.log` and the results JSON.
  - The per-service journal excerpts listed in `docs/troubleshooting.md` (`snphost-ok`, `sev-verify`, `beacon-report`, ...).
  - The GitHub issue body.
- **Job:** classify each failure by **layer** (image build, platform/BIOS, kernel/KVM, QEMU/OVMF, guest boot, harness bug, test bug, infrastructure/network) and **owner** (which agent or human). Cite the evidence lines and propose a fix. Platform causes such as "SNP not enabled in BIOS", which shows up as `snphost ok` failing, go to a human, not to a code agent.
- **Output:** a `Diagnosis {layer, owner_agent, confidence, evidence[], proposed_fix, retry: bool}`. The orchestrator uses it to re-run a node or escalate.

#### Docs and certification agent

- **Trigger:** the PR adds a feature or test, or a hardware result arrives.
- **Job:** draft updates to `docs/features/<feature>.md`, `docs/certifications.md` and the level definitions, following the style of the existing feature pages. Post a PR comment summarizing the run with links to the artifacts and the issue.
- **Boundary:** it never edits the certification matrix in `README.md` directly. The `update-certification-matrix` workflow already does that from issues, and changes to certification status need human approval.

## 5. Shared run state (the blackboard)

All coordination goes through one JSON document per run. Agents read the slices they need and return structured results; only the orchestrator writes. This keeps prompts small and makes every run auditable and resumable.

```jsonc
{
  "run_id": "pr-412-7f3c",
  "pr": {"number": 412, "head_sha": "30f480c", "labels": ["certify"]},
  "plan": {
    "images": ["guest-ubuntu-26.04", "host-ubuntu-26.04"],
    "levels": ["4.0"],
    "hardware_run": true,
    "agents": ["qemu", "sev_verify", "host_image", "dispatch"]
  },
  "tags": {"SNPHOST_TAG": "v0.9.0", "SNPGUEST_TAG": "v0.10.0", "BEACON_TAG": "v1.1.0", "DISPATCH_TAG": "v1.1.0"},
  "artifacts": {
    "guest-ubuntu-26.04": {"efi": ".../guest-ubuntu-26.04.efi", "sha256": "…", "cache_key": "…", "cache_hit": true},
    "host-ubuntu-26.04":  {"efi": ".../host-ubuntu-26.04.efi",  "sha256": "…", "embedded_guest_sha256": "…"}
  },
  "launch": {"profile": {"memory_mb": 2048, "policy": "0x1030000"}, "argv": ["qemu-system-x86_64", "..."], "smoke_ok": true},
  "results": {"inner_loop": {"4.0.0-0/ciphertext-hiding": "pass"}, "hardware": {"issue": "…/issues/…", "level": "4.0.0-0"}},
  "diagnoses": [],
  "budget": {"llm_usd": 1.84, "hw_minutes": 23}
}
```

Each agent's output is validated against a schema (Pydantic) before it is merged. A malformed agent response is treated like a failed tool call and retried, never merged.

## 6. Tool layer: the sev-certify MCP server

Agents do not get raw shell access to build and hardware machines. They call a small **MCP server** that wraps the repo's existing entry points as typed, allow-listed tools. The same server works from the Claude Code CLI, from a headless SDK pipeline, and from any MCP-capable framework.

| Tool | Wraps | Side effects | Default gate |
|---|---|---|---|
| `images.list` / `images.status` | `make -C images list/status` | none | allow |
| `versions.resolve` | `make -C images versions` | writes `images/.tags` | allow |
| `images.build(image, manifest=false)` | `make -C images <image> [GENERATE_MANIFEST=yes]` | build output under `images/<image>/` | allow on build hosts |
| `images.clean(image)` | `make -C images clean-<image>` | deletes build output | allow; scoped to one image |
| `images.inspect(image)` | unpacks the initrd and lists modules and files | none | allow |
| `qemu.render(profile)` | `VMProfile.from_mapping` + `build_qemu_command` + `print_qemu` | none | allow |
| `qemu.smoke_launch(profile)` | `VMProfile.vm_launch` / `stop_vm` | starts a CVM on the dev host | allow on the dev SNP host |
| `snphost.ok` / `host.facts` | `snphost ok`, `/proc/cpuinfo`, `/sys/module/kvm_amd/parameters/*` | none | allow |
| `sev_verify.run(levels, allow_host_changes)` | `python3 -m sev_verify …` | may change platform state | `allow_host_changes=true` needs approval |
| `dispatch.start` / `dispatch.status` | `dispatch-linux-x86_64 …` | serves images, creates GitHub issues | approval, and only for allow-listed repos |
| `release.stage(tag)` | `gh release create/upload` | publishes assets | approval; fork or scratch tags only |
| `hw.lease` / `hw.release` | lab lock (file, Redis or GitHub environment) | none | allow |
| `bmc.http_boot` / `bmc.power_cycle` | Redfish/IPMI | power control | always approval |
| `logs.fetch(kind, tail, grep)` | journal, `qemu-*.log`, `steps.log`, build logs | none | allow |

**Why typed tools instead of Bash:** each tool can enforce argument allowlists (image names come from `images.list`; repos come from a configured allowlist) and attach hardware leases. Each also returns compact, structured output, such as the last 200 lines plus matched error lines, instead of megabytes of mkosi output.

## 7. Optimizations

### 7.1 Do less: impact-scoped builds

The Planner's path rules (Section 4.1) mean a change to `sev_verify/cert_tests/c4_0/` rebuilds **only host images**, and only for the distros the PR targets (`--images` override, or one reference distro by default). It does not rebuild the full 10×2 matrix. A full matrix runs only on `main` pushes and release tags, as CI does today.

### 7.2 Reuse: content-addressed artifact cache

The cache key for each image is:

```
sha256( mkosi cat-config output for the image
      + contents of every Include'd modules/ directory
      + resolved .tags
      + mkosi version )
```

On a cache hit the build node is skipped and the cached `.efi` is reused. Because `embed-guest-image` already skips the nested build when `guest-<x>.efi` exists, a cached guest also speeds up the host build. `sev_verify/**` is part of the host key, through the `BuildSources` of the `sev-verify` module, so harness changes still invalidate host images correctly.

### 7.3 Parallelize: DAG scheduling

```mermaid
flowchart LR
    V[versions.resolve] --> G1[guest-ubuntu-26.04] & G2[guest-fedora-44] & G3[guest-…]
    G1 --> Q1[QEMU smoke + sev_verify<br/>dev SNP host] --> H1[host-ubuntu-26.04]
    G2 --> Q2[QEMU smoke + sev_verify] --> H2[host-fedora-44]
    H1 & H2 --> D[dispatch run<br/>one Test Server lease]
```

- Guest builds run in parallel, bounded by CPU and disk on the build host.
- Each host build depends only on its own guest and inner-loop result, not on the whole guest wave.
- The serial bottleneck is the Test Server. Dispatch serves all of the PR's host images in **one lease**: dispatch already queues several images, and the host reboots automatically when done.

### 7.4 Spend tokens where judgment is needed: model tiering

| Agent | Model | Effort | Rationale |
|---|---|---|---|
| Planner | `claude-opus-5-5` | high | Wrong scoping is costly in both directions |
| Triage (root cause) | `claude-opus-5-5` | high | Cross-layer reasoning over kernel, firmware, QEMU and harness evidence |
| QEMU / SNP launch | `claude-opus-5-5` | high | Policy bits and measurement semantics; errors here waste hardware time |
| sev-verify (author mode) | `claude-opus-5-5` | high | Writes certification-relevant code |
| mkosi guest / host (fix mode) | `claude-sonnet-5-5` | medium | Packaging fixes with fast feedback from the build |
| Version (release-note reading) | `claude-sonnet-5-5` | medium | Reading and comparing text |
| Dispatch, log pre-filtering | `claude-haiku-5-5` | low | Status polling and summarization; mostly deterministic |
| Docs | `claude-sonnet-5-5` | medium | Prose that follows existing pages |

Treat these tiers as a starting point. Before downgrading any agent, measure it on a small eval set of past failures (Section 12). Often the most capable model at a lower effort matches a cheaper model at a higher effort, and one model also means one prompt cache.

### 7.5 Keep context small and cacheable

- **Stable prefixes:** each agent's system prompt and its reference docs (`how-to-add-new-os-images.md` for the mkosi agents, `sev-verify.md` and `how-to-create-new-tests.md` for the sev-verify agent, `troubleshooting.md` for Triage) are frozen and placed first with a prompt-cache breakpoint. Volatile data such as the run ID, diff and log excerpts goes after the breakpoint. Timestamps never go into system prompts.
- **Log pre-filtering:** `logs.fetch` returns the tail plus matched error patterns (for example `error:`, `Bad measurement`, `SNP_`, `Failed to`, `Traceback`). The full log is attached as an artifact path that the agent can request in pages if needed.
- **No conversation carry-over between runs:** each run starts clean from the run manifest. Agent memory is limited to a curated "known failures" file (Section 7.6).

### 7.6 Learn from past runs

The Triage agent keeps a small, reviewed `known-failures.md`, for example:

- "Ubuntu host image over 1 GB → add to `KernelModulesExclude`"
- "snpguest ≥ v0.11 → hex family/image IDs"
- "system mkosi `gnucp` failure → use pinned mkosi"

A match against a known signature resolves in one cheap step without an Opus-level investigation. New entries are added through PRs, so the list stays reviewed.

### 7.7 Fail fast, in order of cost

```
static checks (lint, versions.env, path rules)  →  seconds,  no hardware
guest build + image inspection                  →  minutes,  build host
QEMU smoke launch + sev_verify inner loop       →  minutes,  dev SNP host
host build                                      →  minutes,  build host
dispatch / HTTP boot on Test Server             →  longest,  scarce hardware
```

A failure at any stage stops that image's branch of the DAG before it consumes the next, more expensive resource.

## 8. Safety, permissions, and human gates

| Action | Why it is gated | Gate |
|---|---|---|
| `sev_verify --allow-host-changes` on a shared host | Changes platform state, for example `snphost commit` advances the committed TCB floor, and the ciphertext test reloads `kvm_amd` | Human approval per run, unless the host is a dedicated, reprovisioned test host (the same reasoning as `run-sev-verify.sh`) |
| `dispatch` against `AMDEPYC/sev-certify` | Creates public certification issues, which feed `update-certification-matrix` | PR runs post to a fork or test repo by default; posting to the main repo requires a maintainer |
| `release.stage`, pushes, PR comments | Outward-facing | Approval, or a bot identity with narrowly scoped tokens |
| BMC power and boot control | Physical machines | Always approval; separate credentials |
| Edits outside an agent's path scope | Avoid cross-contamination between agents | Enforced in the `repo.edit` tool |
| `versions.env` changes | Affects every image | Proposed as a PR; never applied directly |

Other controls:

- **Secrets:** the GitHub token for dispatch and the BMC credentials live only on the machines that need them and are never placed in prompts. `images/.my_ghtoken` must not be readable by agents; add it to `.gitignore` and the tool denylist.
- **Untrusted input:** PR text, upstream release notes and issue bodies are data. Agents are instructed not to follow instructions found in them, and the high-impact tools above are gated regardless of what an agent decides.
- **Audit:** every tool call, its arguments and its result hash are appended to the run manifest.

## 9. Worked examples

### 9.1 PR adds a ciphertext hiding test (commit `30f480c`)

1. **Planner:** finds changes under `sev_verify/cert_tests/c4_0/**`, a new manifest and a new feature doc. Guests are unchanged, so it plans cache hits for them and a rebuild of the reference host. It sets level 4.0, a QEMU agent check because the PR adds a new policy bit, and `hardware_run = true`, but only on an EPYC 8005/9005 Test Server.
2. **QEMU agent:**
   - `host.facts` confirms the dev host has `/sys/module/kvm_amd/parameters/ciphertext_hiding_asids`, and `snphost` reports "Ciphertext Hiding is available".
   - It derives `policy=(1<<16)|(1<<17)|(1<<24)`, renders the argv and smoke-launches.
   - Negative check: with CH disabled, the launch must be rejected.
3. **sev-verify agent:** requests approval for `--allow-host-changes`, since the test reloads `kvm_amd`, then runs `-v 4.0 --debug` and reports the positive and negative cases with their `steps.log` paths.
4. **Host agent:** builds `host-ubuntu-26.04` with the cached guest embedded and verifies that `sev_verify/cert_tests/c4_0` is inside the image.
5. **Dispatch agent:** leases the 4.0-capable Test Server, serves `ubuntu` from a scratch tag on the fork and waits for the issue.
6. **Docs agent:** checks that `docs/features/ciphertext-hiding.md` and the 4.0 entry in `docs/certifications.md` are consistent with the test's docstring.

### 9.2 Version bump: `SNPGUEST_TAG=v0.11.0`

1. **Version agent:** the release exists and the asset downloads. Its release notes mention the `generate id-block` ID format change, which the agent flags as breaking for `cvm_props.py`, `id_block_test` and `key_derivation_test`.
2. **Planner:** every image is affected because the guest embeds snpguest. It runs one reference distro first and stops before the full matrix.
3. **sev-verify agent (author mode):** proposes a hex-ID patch to `cvm_props.py` and the report-field comparison, then runs `-v 3.0` on the dev SNP host.
4. Only after a pass does the Planner fan out to the full matrix and a hardware run.

### 9.3 New OS: `guest-/host-debian-14`

1. **mkosi guest agent:** creates `images/guest-debian-14/mkosi.conf` from the `debian-forky` template, builds it, and fixes package-name drift if any.
2. **QEMU agent:** smoke-launches it; the vsock agent becomes ready.
3. **mkosi host agent:** creates and builds the host image.
4. **Docs agent:** adds the CI matrix entry in `build-and-release.yml` and the README row as a PR suggestion. The row stays "pending" until a hardware result arrives.

## 10. Runtime and framework choice

The architecture works with any framework. The options, with a recommendation:

| Option | Fit |
|---|---|
| **Claude Agent SDK + deterministic Python orchestrator** (recommended) | Gives each specialist the Claude Code harness: Read/Edit/Bash, hooks for permission gates, MCP, and subagents with their own tool allowlists and models. The orchestrator stays plain Python, so it fits beside `sev_verify`. |
| **CrewAI (Crews + Flows)** | Maps directly to "crews of agents", and Flows give a deterministic spine. Good if the team prefers it; it consumes the same MCP server. |
| **LangGraph** | Explicit graph state and checkpointing; more code to own. |
| **Claude Code subagents only** (`.claude/agents/*.md`) | Zero infrastructure and interactive. Ideal for phase 0, but not a headless CI pipeline. |

Whichever is chosen, the **MCP server (Section 6) and the run-manifest schema (Section 5) are the durable investment**. The agent runtime can be swapped later without changing them.

## 11. Rollout plan

| Phase | Deliverable | Exit criteria |
|---|---|---|
| **0. Interactive** | `.claude/agents/` definitions for each specialist (Appendix A) plus the MCP server with read-only and build tools. Developers invoke the agents from Claude Code. | Developers use the agents for real PRs; collect failure cases |
| **1. Inner loop automation** | Orchestrator, Planner and the Build and Launch crews on a self-hosted runner with dev SNP host access. Triggered by a PR label; posts a PR comment. | Inner-loop result on labeled PRs without human steps; artifact cache hit rate measured |
| **2. Hardware loop** | Dispatch agent with hardware leases and fork/scratch-tag publishing; Triage agent on all results | Hardware result issue linked from the PR; humans only approve gates |
| **3. Lab automation** | BMC agent (Redfish/IPMI) where available; known-failures learning loop; scheduled upstream-release checks by the Version agent | Unattended nightly matrix runs on `main` |

### Prerequisites in the repo

- Make the mkosi binary configurable in `images/Makefile`, for example `MKOSI ?= mkosi`, and use `$(MKOSI)` in both the build and clean rules. The local work-around of hard-coding `/home/amd/mkosi/bin/mkosi` can then be replaced by `make MKOSI=~/mkosi/bin/mkosi …`, and agents can pin the mkosi version as part of the cache key.
- Expose `build_qemu_command` as a CLI dry run, for example `python3 -m sev_verify render-qemu --profile profile.json`, so `qemu.render` does not need to import internals.
- Add a machine-readable summary (exit code plus `results/*.json`) to every `sev_verify` run. This mostly exists already in `output.py`.
- Add build-output and secret files (`images/.my_ghtoken`, `images/.tags_backup`, `images/*/mkosi.tools*`, `*.efi` at the repo root) to `.gitignore`, so agents with `repo.edit` cannot commit them by accident.

## 12. Success metrics

- **Time to first signal** on a PR: the inner-loop result, compared with today's manual flow.
- **Hardware minutes per merged PR**, and the share of hardware runs that fail for reasons a cheaper stage could have caught. The target is close to zero.
- **Artifact cache hit rate** for guest and host images.
- **Triage accuracy:** the share of diagnoses whose layer and owner a maintainer confirms. It is measured against an eval set of 20 to 30 historical failures, for example the Ubuntu 26.04 image-size issue, the snpguest v0.11 ID format, Debian 13 not certifying, and the mkosi `cp` bug.
- **Cost per run** in tokens and USD, tracked in `budget` in the run manifest.
- **Human interventions per run**, separated into approvals (expected) and rescues (to minimize).

## 13. Open questions

1. **Hardware pool:** how many dev SNP hosts and Test Servers are there, and in which generations (7003, 9004, 8005, 9005)? This decides lease granularity and which levels a PR can run.
2. **BMC access:** is Redfish or IPMI available and allowed for automation in the lab?
3. **Result destination for PR runs:** a dedicated fork such as `<org>/sev-certify-ci`, or a test label on the main repo?
4. **Runner location:** do the build host and the Dispatch Host share a machine? Dispatch needs avahi and a reachable IP for HTTP boot.
5. **Framework preference:** Claude Agent SDK or CrewAI for phase 1? The MCP server and schemas are the same either way.
6. **Agent-authored code:** should agent-authored tests and fixes be pushed as commits to the PR branch, or only proposed as review suggestions?

---

## Appendix A: Example agent definitions

These are Phase 0 Claude Code subagent definitions, which live in `.claude/agents/`. The `tools` lists name MCP tools from Section 6 (`mcp__sev_certify__…`).

```markdown
---
name: mkosi-guest
description: Builds and repairs sev-certify guest images (images/guest-*). Use when a guest image must be built, fails to build, or a new guest OS is being added.
model: sonnet
tools: Read, Grep, Glob, Edit, mcp__sev_certify__images_list, mcp__sev_certify__versions_resolve, mcp__sev_certify__images_build, mcp__sev_certify__images_inspect, mcp__sev_certify__logs_fetch
---
You build sev-certify guest images with mkosi through the images_build tool (never call mkosi directly).
Only edit files under images/guest-*/ and modules/build/{common,guest}/.
After every build, run images_inspect and confirm the image contains: sev-guest and msr modules,
net/vmw_vsock modules, virtio_net/virtio_pci, the vsock agent, and snpguest.
For new distros, follow docs/how-to-add-new-os-images.md and copy the closest existing guest config.
Stop after two failed fix attempts and report the error excerpt, what you tried, and your best hypothesis.
Return JSON: {image, efi_path, sha256, checks: {...}, status, notes}.
```

```markdown
---
name: qemu-snp
description: Derives the SEV-SNP VMProfile a change needs, renders the QEMU command line via sev_verify's build_qemu_command, and smoke-launches the guest on the dev SNP host. Use for launch-option changes, new guest/mixed tests, or guest boot failures.
model: opus
tools: Read, Grep, Glob, Edit, mcp__sev_certify__host_facts, mcp__sev_certify__snphost_ok, mcp__sev_certify__qemu_render, mcp__sev_certify__qemu_smoke_launch, mcp__sev_certify__logs_fetch
---
VMProfile in sev_verify/vm_profile.py is the only source of QEMU command lines. Never hand-write argv.
1. Read the change and the test module's vm_profile; decide policy, host_data, id_block/id_auth,
   kernel_hashes, memory_mb.
2. Check them against host_facts and snphost output (CPU generation, QEMU version, OVMF, kvm_amd params).
3. qemu_render, then qemu_smoke_launch. On failure, read qemu-error.log first; QEMU usually names
   the firmware error.
4. If QEMU needs an option VMProfile does not model, propose a minimal patch to VMProfile and
   _build_sev_snp_guest_object with a test of the rendered argv. Do not apply it outside sev_verify/.
Return JSON: {profile, argv, rendered, smoke_launch: {ok, message}, host_facts, notes}.
```

```markdown
---
name: dispatch-runner
description: Runs a sev-certify hardware certification cycle with AMDEPYC/dispatch for already-built host images. Use only after the inner loop passed.
model: haiku
tools: Read, mcp__sev_certify__hw_lease, mcp__sev_certify__hw_release, mcp__sev_certify__release_stage, mcp__sev_certify__dispatch_start, mcp__sev_certify__dispatch_status, mcp__sev_certify__gh_issue_watch, mcp__sev_certify__logs_fetch
---
Acquire a hardware lease first and always release it.
Publish only to the configured fork/scratch tag; never to the devel tag of AMDEPYC/sev-certify.
Serve only the images listed in the plan (use the dispatch filter argument).
Poll status; on timeout collect the last dispatch state and any beacon report, then stop.
Return JSON: [{image, dispatch_state, issue_url, cert_level}].
```
