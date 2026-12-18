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
7. [Hardware selection](#7-hardware-selection)
8. [Optimizations](#8-optimizations)
9. [Safety, permissions, and human gates](#9-safety-permissions-and-human-gates)
10. [Worked examples](#10-worked-examples)
11. [Runtime and framework choice](#11-runtime-and-framework-choice)
12. [Rollout plan](#12-rollout-plan)
13. [Success metrics](#13-success-metrics)
14. [Open questions](#14-open-questions)
15. [Appendix: example agent definitions](#appendix-a-example-agent-definitions)

---

## 1. Motivation

Validating a PR in sev-certify end to end takes many manual steps on several machines:

1. Work out which of the 20 images (`images/{guest,host}-<distro>-<release>`) the change affects.
2. Resolve component tags (`make versions`) and build the guest images with mkosi.
3. Work out the SNP launch options the change needs (policy bits, `host_data`, ID block, ...), then launch the guest on an SNP host and check that it boots.
4. Run `python3 -m sev_verify` against the guest `.efi` to iterate on tests.
5. Build the host image. It embeds the guest image (`modules/build/host/embed-guest-image`) and the `sev_verify` tree.
6. Pick a Test Server of the right EPYC generation, start `dispatch` on the Dispatch Host, HTTP-boot the Test Server, and wait for beacon to report back and for the GitHub issue.
7. When something fails, read `journalctl` output, `qemu-error.log`, `steps.log` and the issue to find out which of the steps above broke.

Each step needs different expertise: mkosi and distro packaging, QEMU/SEV-SNP launch semantics, the sev_verify harness, lab hardware, and the dispatch/beacon/BMC workflow. Each also has its own failure modes. That is a good fit for **specialized agents with narrow tools and narrow context**, coordinated by a planner. One general agent with every tool and every log in context would do worse.

**Goals**

- Shorten the time from PR to a trustworthy hardware result.
- Spend scarce SNP hardware time only on changes that have already passed cheaper checks, and only on the least capable machine that can run them.
- Turn failures into routed, evidence-backed diagnoses instead of raw logs.
- Keep every step reproducible: an agent drives the existing `make`, `mkosi`, `sev_verify` and `dispatch` entry points and never replaces them.

**Non-goals**

- Replacing `build_qemu_command()`, the Makefile, or the GitHub workflows with LLM output.
- Letting agents certify anything on their own. Certification issues and matrix updates stay human-approved.

## 2. Design principles

1. **Deterministic spine, agentic edges.** The pipeline order (resolve, build guest, launch, verify, build host, dispatch) is a fixed DAG run by ordinary code. LLM agents act only at *judgment points*: interpreting a PR, writing or fixing configuration, choosing launch options, and diagnosing failures. A run in which every step succeeds makes **no LLM calls** after planning.
2. **Existing code is the source of truth.** The QEMU agent never hand-writes a QEMU command line. It fills in a `VMProfile` and calls `build_qemu_command()` (`sev_verify/vm_profile.py`). The mkosi agents call `make -C images <image>`, which applies `versions.env` validation and the `.tags` env file. If an option is missing, the agent proposes a code change to the canonical builder; it does not work around it.
3. **One agent, one responsibility, one toolset.** Each agent gets only the tools for its job: the guest-image agent cannot power-cycle a server, and the dispatch agent cannot edit `mkosi.conf`.
4. **Pass handles, not payloads.** Agents exchange artifact paths, hashes and log excerpts through a shared run manifest (Section 5). Whole logs and images never go into prompts.
5. **Cheapest signal first, on the cheapest fitting hardware.** Static checks come before builds, builds before a QEMU smoke launch on a dev SNP host, and the smoke launch before a full HTTP-boot dispatch cycle. Hardware is chosen by capability, not by habit (Section 7).
6. **Bounded autonomy.** Every agent has a retry budget, typically two fix attempts. When the budget runs out, the agent escalates to a human with its evidence and stops retrying.

## 3. Architecture overview

```mermaid
flowchart TB
    PR[GitHub PR / label / manual trigger] --> ORCH

    subgraph CTRL[Control plane]
        ORCH[Orchestrator<br/>deterministic DAG runner]
        PLAN[Planner agent<br/>PR triage and impact analysis]
        HWS[Hardware scheduler<br/>inventory, selection, leases]
        BB[(Run manifest<br/>blackboard)]
        ORCH <--> PLAN
        ORCH <--> HWS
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

    ORCH --> VER --> GIMG --> QEMU --> TEST --> DISP
    GIMG --> HIMG --> DISP
    DISP --> BMC
    GIMG -. failure .-> TRIAGE
    QEMU -. failure .-> TRIAGE
    TEST -. failure .-> TRIAGE
    HIMG -. failure .-> TRIAGE
    DISP -. results .-> TRIAGE
    TRIAGE -. routed fix request .-> ORCH
    TRIAGE --> DOCS

    MCP[[sev-certify MCP server<br/>typed tools: make, mkosi, VMProfile,<br/>sev_verify, dispatch, gh, logs, hw]]
    BUILD --- MCP
    LAUNCH --- MCP
    HW --- MCP
    INSIGHT --- MCP
```

The host build starts as soon as its guest image is ready and runs **in parallel** with the inner loop (Section 8.3). Dispatch waits for both.

**Where things run** (machine sizing is in Section 7.1)

| Location | Runs | Notes |
|---|---|---|
| Control plane host | Orchestrator, Planner, Hardware scheduler, Insight crew | No SNP, no GPU. Models are called over the API. |
| Build host | Build crew | Needs mkosi 26, the version CI uses. On Ubuntu 25.10 the distro mkosi 25.3 fails with `gnucp not found`, so local builds use a project-local mkosi 26 in `.mkosi/`, put first on `PATH` with `source .mkosi-env`. |
| Dev SNP host | QEMU agent, sev-verify agent (inner loop) | An SNP-enabled EPYC machine running a normal OS. Runs `sev_verify` directly against the guest `.efi`, without HTTP boot. |
| Dispatch Host | Dispatch agent | Runs `dispatch-linux-x86_64` at `DISPATCH_TAG`. Needs avahi, `gh` auth, and the same network segment as the Test Servers. |
| Test Server | Nothing agentic | Boots the host image over HTTP into RAM. `sev-verify.service` runs and beacon reports back. |

## 4. The crews and their agents

Each agent card lists its **trigger**, **inputs**, **tools**, **output contract** and **model tier**. Model tiers follow Section 8.5.

### 4.1 Control plane

#### Orchestrator (code, not an LLM)

- A small Python state machine that runs the DAG built by the Planner. It handles parallelism, retries, timeouts, artifact caching (Section 8) and hardware leases through the Hardware scheduler (Section 7).
- It calls an agent only when a node needs judgment or a deterministic step has failed.
- It owns the run manifest (Section 5) and all writes to it.

#### Hardware scheduler (code, not an LLM)

- Keeps the lab inventory and live health state, and picks the dev SNP host and Test Server for each run using the rules in Section 7.3.
- Issues and expires leases. Platform-mutating tests get **exclusive** leases.
- Hardware choice is a deterministic decision with clear rules. Using an LLM for it would add cost and make the choice harder to audit.

#### Planner agent: PR triage and impact analysis

- **Trigger:** a PR is opened or updated, or a `certify` label is applied, or the run is started manually.
- **Inputs:** the PR diff, title and body, plus the path-impact rules below.
- **Tools:** `git.diff`, `images.list`, `repo.read` (read-only).
- **Output:** a `Plan`: the images to build; the certification levels and **individual tests** to run; the hardware requirements (minimum EPYC generation, features such as ciphertext hiding, exclusivity); whether a hardware run is needed; and which agents to involve.

The Planner starts from **deterministic path rules** and adds judgment only for the parts the rules cannot decide, such as "this PR adds a new SNP policy bit, so the QEMU agent is needed". When the rules alone decide the whole plan, as for docs-only or single-image changes, the Planner makes no LLM call.

| Changed path | Impact |
|---|---|
| `images/guest-<x>/**` | Rebuild `guest-<x>` and `host-<x>`, because the host embeds the guest |
| `images/host-<x>/**` | Rebuild `host-<x>` only |
| `modules/build/common/**`, `modules/build/guest/**`, `modules/system/guest/**`, `modules/report/guest/**` | Rebuild every guest image, and so every host image |
| `modules/build/host/**`, `modules/{system,test,stop}/host/**` | Rebuild every host image; reuse the guest images |
| `sev_verify/**` | Rebuild host images, which copy `sev_verify` in through `BuildSources`; run the inner loop on the dev SNP host first |
| `sev_verify/cert_tests/<cN>/**` | As above, limited to the affected certification level(s) and, first, the changed tests |
| `versions.env` | Run the Version agent first; for `SNPGUEST_TAG`, rebuild every guest and host; for `SNPHOST_TAG`/`BEACON_TAG`, rebuild every host |
| `docs/**`, `*.md` | Docs agent only; no builds (matches `paths-ignore` in `build-and-release.yml`) |

### 4.2 Build crew

#### Version agent

- **Trigger:** `versions.env` changed, or a scheduled check for new upstream releases.
- **Tools:** `make versions` / `make check-versions` (deterministic), `gh.release.view`, `web.fetch` limited to the release notes of `virtee/snphost`, `virtee/snpguest`, `AMDEPYC/beacon` and `AMDEPYC/dispatch`.
- **Job:** confirm that pinned tags exist and their assets download, which the Makefile already checks. Then read the upstream release notes for **behavior changes that affect sev-certify**. The comment above `SNPGUEST_TAG` in `versions.env` is the model case: snpguest v0.11.0 changed `--family-id`/`--image-id` from 16-char ASCII to 32-char hex, which breaks `cvm_props.py`. The agent's value is catching that kind of breakage *before* a build.
- **Also checks dev SNP hosts** (through `host.facts`): the tools the harness calls there must match `versions.env`. A dev host with snpguest 0.11.0 in `/usr/local/bin` fails the ID-block tests even though the images are correct.
- **Output:** a compatibility report and, if needed, a routed request to the sev-verify agent, for example "update `cvm_props.py` for hex IDs".
- **Cost note:** scheduled release checks are not urgent, so they go through the Message Batches API (Section 8.5).

#### mkosi guest agent

- **Trigger:** the Plan lists `guest-*` images.
- **Tools:** `images.build(images[], generate_manifest)` (wraps a **single** `make -C images -j<N> <image>...` call; Section 8.3), `mkosi.summary`, `mkosi.cat_config`, `images.inspect` (lists kernel modules and files in the built `.efi`/initrd), and `repo.edit` limited to `images/guest-*/` and `modules/build/{common,guest}/`.
- **Job:**
  - Builds run deterministically and in parallel. The agent is invoked only on failure, or when the PR **adds a new OS**. In that case it writes `images/guest-<distro>-<release>/mkosi.conf` from `docs/how-to-add-new-os-images.md` and the closest existing distro.
  - While it iterates on a fix, it rebuilds with `--incremental=yes`, so each attempt reuses the cached package-install state (Section 8.2).
  - **Post-build checks**, which are SEV-specific and cheap:
    - `sev-guest`, `msr`, the `vmw_vsock` modules and the `virtio_net` modules are present, since `KernelModulesExclude=.*` makes these easy to lose.
    - The vsock agent and `snpguest` binary are in the image.
    - Image size is within budget. Measured guest `.efi` sizes are 113–206 MB.
- **Typical fixes:** a distro package was renamed, a `KernelModulesInclude` path is wrong for the distro's kernel layout, a repository key fetch failed.
- **Output:** `{image, efi_path, sha256, tags, manifest_path?, checks}`.

#### mkosi host agent

- **Trigger:** the matching guest artifact is ready. The agent does **not** wait for the inner loop (speculative build; Section 8.3).
- **Tools:** the same as the guest agent, with `repo.edit` limited to `images/host-*/` and `modules/build/host/`.
- **Job:**
  - Build `host-<x>` with the already-built `guest-<x>.efi` in place, so `embed-guest-image` takes its "embedding found efi" path instead of running a nested mkosi build. This saves a full guest build per host image and guarantees that the guest tested in the inner loop is the one embedded.
  - **Post-build checks:**
    - `qemu-system-x86_64` resolves; `format-qemu-binary` creates the symlink on CentOS and Rocky.
    - An SEV-capable OVMF exists at one of `DEFAULT_OVMF_CANDIDATES`.
    - `/usr/local/lib/guest-image/guest.efi` matches the guest artifact hash.
    - `sev-verify.service` and `beacon` are present.
    - Image size is within budget: a measured host `.efi` is about 606 MB, and the Ubuntu 26.04 `KernelModulesExclude` list exists because the image must stay under 1 GB for HTTP boot.
- **Output:** as for the guest agent, plus `embedded_guest_sha256`. If the inner loop later fails, the orchestrator discards the speculative host image.

### 4.3 Launch and verify crew

#### QEMU / SNP launch agent

This agent turns *what a PR needs* into *a verified guest launch*.

- **Trigger:** the Plan says the PR touches launch semantics (new policy bits, `host_data`, ID block, kernel hashes, memory, vsock), adds a `scope = "guest"|"mixed"` test, or the image changed.
- **Inputs:** the guest artifact, the PR diff, the test module's `vm_profile`, and the facts of the dev host the scheduler leased.
- **Tools:**
  - `snphost.ok` and `snphost.show` for platform capabilities on the dev SNP host.
  - `host.facts`: CPU family/model, QEMU version, OVMF paths, tool versions, and `kvm_amd` parameters such as `ciphertext_hiding_asids`.
  - `qemu.render(profile)`: a dry run that returns the argv from `build_qemu_command()` plus the `print_qemu()` output.
  - `qemu.smoke_launch(profile)`: wraps `VMProfile.vm_launch(wait_for_boot=True)` and `stop_vm`, and returns `ok`, `message`, and the `qemu-error.log`/`qemu-boot.log` tails.
  - `repo.edit` limited to `sev_verify/vm_profile.py` and test modules.
- **Job:**
  1. **Derive the `VMProfile`** from the PR. Example: a test that requires ciphertext hiding needs `policy = (1<<16)|(1<<17)|(1<<24)`, as in `cert_tests/c4_0/c4_0_0_0/ciphertext_test.py`.
  2. **Check it against the host** before launching. Is `cbitpos=51` correct for this CPU? Does this QEMU build support every `sev-snp-guest` property in use? Does the platform report the capability the policy requires? If not, the scheduler has picked the wrong machine; report that as a hardware mismatch, not a test failure.
  3. **Render, then smoke-launch** on the dev SNP host. Record the exact command, which `--debug` also writes to `qemu-command.log`. If the PR changes nothing about the launch, skip the separate smoke launch: the first `vm_launch` step of the sev-verify run is an equivalent check.
  4. **If QEMU needs an option that `VMProfile` does not model yet,** such as a new `sev-snp-guest` property, propose a small patch to `VMProfile` and `_build_sev_snp_guest_object()`, with a unit test of the rendered argv. The agent does not bypass the builder with a hand-written command line.
  5. **Interpret launch failures.** QEMU stderr usually names the cause, for example `SNP_LAUNCH_FINISH ... 'Bad measurement'`. The agent maps it to policy, ID block/auth, firmware or OVMF problems and routes the fix.
- **Output:** `{profile, argv, rendered, smoke_launch: {ok, boot_seconds, message}, host_facts}`. A human can paste `rendered` into a shell, so the result is the same as following `docs/how-to-run-guest-manually.md`.

#### sev-verify agent: test author and runner

- **Trigger:** the PR adds or changes tests or `sev_verify` code, or the Plan asks for an inner-loop run.
- **Tools:**
  - `sev_verify.run(guest_efi, levels, tests?, debug=True, allow_host_changes=<gated>)`, which wraps `python3 -m sev_verify` with per-run `--artifacts-dir`/`--output-dir`. The `tests` filter needs a small harness change (Section 12, prerequisites).
  - `sev_verify.list_tests`, `results.read`.
  - `repo.edit` limited to `sev_verify/cert_tests/**`, `sev_verify/*.py` and `docs/how-to-create-new-tests.md`.
- **Job:**
  - **Author mode:** for a feature request, write the test module (`steps()`, `vm_profile`, callable handlers that return `StepHandlerResult`) and its manifest entry, following `docs/how-to-create-new-tests.md`. Set `host_changes = true` when the test changes platform state, as `snphost commit` and the `kvm_amd` reload in the ciphertext test do.
  - **Runner mode:** run on the leased dev SNP host against the guest `.efi`. This is the fast inner loop, with no host image and no HTTP boot. Run in two stages:
    1. The PR's **changed tests only**, for the fastest signal.
    2. The full affected level(s), to catch regressions.

    Then summarize `results/*.json` and the per-test `steps.log`.
- **Output:** a per-test pass/fail table, artifact directory paths and, on failure, a handoff to the Triage agent.

### 4.4 Hardware crew

#### Dispatch agent

- **Trigger:** the inner loop passed, the host images are built, and the Plan asks for a hardware certification run.
- **Tools:**
  - `dispatch.fetch(tag)`: downloads `dispatch-linux-x86_64` at `DISPATCH_TAG`, using the script in `docs/how-to-generate-certs.md`. The binary is cached per tag.
  - `dispatch.start(owner, repo, tag, filter)` and `dispatch.status`, which parse dispatch's per-image workflow state.
  - `release.stage`, which uploads the PR's host images to a **scratch release tag on a fork or test repo**. `devel` is not used for PR runs. It uploads only assets whose sha256 differs from what the tag already holds.
  - `gh.issue.watch`.
  - The `hw.lease` and `hw.release` calls for the Test Server chosen by the scheduler.
- **Job:** serve exactly the host images from this run, using the dispatch filter argument. Batch every image for the same Test Server into **one lease**. Wait for each image to reach the final state and watch for the result issue. On a timeout, collect what evidence exists, such as the last dispatch state and the beacon report if any, and hand it to Triage.
- **Output:** `{image, test_server, dispatch_state, issue_url, cert_level}` for each image.

#### BMC / boot agent (optional, phase 3)

- Only where the lab exposes Redfish or IPMI: set the one-time HTTP boot target (`http://<dispatch-ip>:8080/dispatch?foo.efi`) and power-cycle. Without BMC access a human performs this step, and the Dispatch agent waits.
- Also used by the scheduler to recover a Test Server whose lease expired, for example when it hangs during boot.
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
- **Job:** classify each failure by **layer** (image build, platform/BIOS, kernel/KVM, QEMU/OVMF, guest boot, harness bug, test bug, hardware mismatch, infrastructure/network) and **owner** (which agent or human). Cite the evidence lines and propose a fix.
  - Platform causes such as "SNP not enabled in BIOS", which shows up as `snphost ok` failing, go to a human, not to a code agent. They also mark the machine unhealthy in the inventory (Section 7.3), so the scheduler stops choosing it.
  - The known-failure matcher runs first (Section 8.6). The model is called only for failures that match no known signature.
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
    "tests_first": ["ciphertext-hiding"],
    "hardware_requirements": {"min_generation": "8005", "features": ["ciphertext_hiding"], "exclusive": true},
    "hardware_run": true,
    "agents": ["qemu", "sev_verify", "host_image", "dispatch"]
  },
  "tags": {"SNPHOST_TAG": "v0.9.0", "SNPGUEST_TAG": "v0.10.0", "BEACON_TAG": "v1.1.0", "DISPATCH_TAG": "v1.1.0"},
  "hardware": {
    "dev_host":    {"name": "snp-dev-turin-01", "lease": "L-91", "exclusive": true},
    "test_server": {"name": "snp-test-sorano-02", "lease": "L-94"}
  },
  "artifacts": {
    "guest-ubuntu-26.04": {"efi": ".../guest-ubuntu-26.04.efi", "sha256": "…", "cache_key": "…", "cache_hit": true},
    "host-ubuntu-26.04":  {"efi": ".../host-ubuntu-26.04.efi",  "sha256": "…", "embedded_guest_sha256": "…", "speculative": true}
  },
  "launch": {"profile": {"memory_mb": 2048, "policy": "0x1030000"}, "argv": ["qemu-system-x86_64", "..."], "smoke_ok": true},
  "results": {"inner_loop": {"4.0.0-0/ciphertext-hiding": "pass"}, "hardware": {"issue": "…/issues/…", "level": "4.0.0-0"}},
  "diagnoses": [],
  "budget": {"llm_usd": 1.84, "llm_calls": 4, "hw_minutes": 23, "queue_wait_minutes": 6}
}
```

Each agent's output is validated against a schema (Pydantic) before it is merged. A malformed agent response is treated like a failed tool call and retried, never merged.

## 6. Tool layer: the sev-certify MCP server

Agents do not get raw shell access to build and hardware machines. They call a small **MCP server** that wraps the repo's existing entry points as typed, allow-listed tools. The same server works from the Claude Code CLI, from a headless SDK pipeline, and from any MCP-capable framework.

| Tool | Wraps | Side effects | Default gate |
|---|---|---|---|
| `images.list` / `images.status` | `make -C images list/status` | none | allow |
| `versions.resolve` | `make -C images versions` | writes `images/.tags` | allow |
| `images.build(images[], manifest=false, incremental=false)` | one `make -C images -j<N> <image>... [GENERATE_MANIFEST=yes]` with the shared tools tree and caches (Section 8.2) | build output under `images/<image>/` | allow on build hosts |
| `images.clean(image)` | `make -C images clean-<image>` | deletes build output | allow; scoped to one image |
| `images.inspect(image)` | unpacks the initrd and lists modules and files | none | allow |
| `qemu.render(profile)` | `VMProfile.from_mapping` + `build_qemu_command` + `print_qemu` | none | allow |
| `qemu.smoke_launch(profile)` | `VMProfile.vm_launch` / `stop_vm` | starts a CVM on the dev host | allow on the leased dev SNP host |
| `snphost.ok` / `host.facts` | `snphost ok`, `/proc/cpuinfo`, `/sys/module/kvm_amd/parameters/*`, tool `--version` output | none | allow |
| `sev_verify.run(levels, tests, allow_host_changes)` | `python3 -m sev_verify …` | changes platform state for some tests (Section 9) | exclusive lease; `allow_host_changes=true` needs approval |
| `dispatch.start` / `dispatch.status` | `dispatch-linux-x86_64 …` | serves images, creates GitHub issues | approval, and only for allow-listed repos |
| `release.stage(tag)` | `gh release create/upload`, uploading only changed assets | publishes assets | approval; fork or scratch tags only |
| `hw.inventory` / `hw.select(requirements)` | lab inventory and the scheduler (Section 7) | none | allow |
| `hw.lease` / `hw.release` | scheduler lock (file, Redis or GitHub environment) | none | allow |
| `bmc.http_boot` / `bmc.power_cycle` | Redfish/IPMI | power control | always approval |
| `logs.fetch(kind, tail, grep)` | journal, `qemu-*.log`, `steps.log`, build logs | none | allow |

**Why typed tools instead of Bash:** each tool can enforce argument allowlists (image names come from `images.list`; repos come from a configured allowlist) and attach hardware leases. Each also returns compact, structured output, such as the last 200 lines plus matched error lines, instead of megabytes of mkosi output.

## 7. Hardware selection

The hardware question has two parts: **which machines the orchestrator and crews run on** (Section 7.1), and **how the orchestrator picks SNP hardware for each run** (Sections 7.2 to 7.4).

### 7.1 Machine roles and sizing

| Role | Recommended | Why |
|---|---|---|
| **Control plane** (orchestrator, Planner, scheduler, Insight crew, MCP front end) | VM or container: 4–8 vCPU, 16–32 GB RAM, 100 GB SSD. **No GPU.** | Models run behind the API; the orchestrator only waits on tools and network. Durable storage for run manifests lets an interrupted run resume. It must not run on a dev SNP host or Test Server: those get `kvm_amd` reloaded, TCB config changed, or rebooted by design. It needs outbound HTTPS to GitHub and the Claude API, and reachability to build hosts, dev hosts and the Dispatch Host. |
| **Build host** | x86_64 server: 32+ cores, 64–128 GB RAM, 1 TB+ NVMe, fast link to distro mirrors or a local package proxy | mkosi builds are dominated by package download and install and by initrd compression, so storage and mirror bandwidth matter as much as cores. Disk is sized from measured artifacts: guest `.efi` 113–206 MB, host `.efi` about 606 MB, and today a separate tools tree of about 1.1 GB **per image directory** (about 22 GB for 20 images; one shared tree removes all but one, Section 8.2). Add the package cache and several runs of cached artifacts. SNP is not required. |
| **Dev SNP host** (inner loop) | An SEV-SNP-enabled EPYC server per generation you certify (Section 7.2), with `snphost ok` passing, `OVMF.amdsev.fd`, a QEMU with `sev-snp-guest`, and tools matching `versions.env` | Must be **dedicated to testing**: the harness changes platform-global state (Section 9). RAM: the host plus 4 GB per concurrent guest (`VMProfile` default 4096 MB). A large dev host can also be a build host, because mkosi builds do not use KVM or SEV. Schedule both on one machine only when build I/O does not slow the inner-loop timeouts. |
| **Dispatch Host** | Small VM or box: 2–4 vCPU, 8 GB RAM, disk for one set of served host images (about 10 GB for the full matrix), wired with a stable IP | Must share an L2 segment/VLAN with the Test Servers for avahi (mDNS) and plain-HTTP boot on port 8080. It can share a machine with the control plane if that machine is on the lab network. |
| **Test Server pool** | At least one SNP-enabled server per EPYC generation you certify, with HTTP boot configured and **BMC (Redfish) access** | The host image is booted into RAM (about 0.6 GB) and launches guests of 2–4 GB, so any production-class server is large enough. BMC access turns the manual boot step into an API call and allows recovery when a machine hangs. |

### 7.2 Certification level to hardware mapping

Taken from the README matrix columns and `docs/certifications.md`:

| Level | Features | Minimum generation | Eligible generations |
|---|---|---|---|
| 3.0.x | SNP attestation; key derivation, TCB config/commit, ID block | EPYC 7003 (Milan) | 7003, 9004, 8005, 9005 |
| 3.1.x | Memory hotplug, vector mitigation, Cloud Hypervisor | EPYC 9004 (Genoa) | 9004, 8005, 9005 |
| 4.0.x | Ciphertext hiding (`manifest.toml`: "AMD EPYC 8005+") | EPYC 8005 (Sorano) | 8005, 9005 |
| 4.1.x | Not yet defined in `docs/certifications.md` | EPYC 9005 (Turin) | 9005 |

Generation is necessary but not sufficient. A 4.0 run also needs the BIOS to expose `CIPHERTEXT_HIDING_DRAM_CAP` and `kvm_amd` to support `ciphertext_hiding_asids`, so the scheduler matches on **probed features**, not just CPU model.

### 7.3 How the orchestrator selects hardware

The scheduler keeps an inventory, under version control, plus a live health cache:

```yaml
# lab/inventory.yaml (example)
- name: snp-dev-genoa-01
  role: dev_host            # dev_host | test_server | build | dispatch
  generation: "9004"        # 7003 | 9004 | 8005 | 9005
  features: [snp]           # probed and refreshed by host.facts / snphost ok
  exclusive_ok: true        # dedicated; platform-mutating tests allowed
  bmc: redfish://10.0.0.21
  also_build_host: true
- name: snp-test-sorano-02
  role: test_server
  generation: "8005"
  features: [snp, ciphertext_hiding]
  dispatch_host: dispatch-lab-a
  bmc: redfish://10.0.0.34
```

For each run, the scheduler takes the Plan's `hardware_requirements` and works through these steps:

1. **Derive requirements.** The highest level in the Plan sets the minimum generation (Section 7.2). Tests set required features, for example ciphertext hiding for 4.0. Tests that change platform state (Section 9) set `exclusive`.
2. **Filter by capability and health.** Keep machines whose generation and probed features satisfy the requirements, whose last health probe passed, and, for exclusive work, that have `exclusive_ok`. Drop machines that Triage marked unhealthy.
3. **Choose the least capable fit.** Among eligible machines, prefer the oldest generation that satisfies the run. A 3.0-only PR goes to Milan or Genoa, which keeps the scarce 8005/9005 machines free for 4.x work. Exception: if a PR needs several levels, one machine that covers all of them wins over two leases.
4. **Prefer warm machines.** Among equal choices, prefer a dev host that already holds this run's guest `.efi` (matched by sha256), and a Test Server already attached to an idle Dispatch Host.
5. **Health-check at lease time.** Run `snphost ok` and refresh `host.facts` on a dev host before handing it out, which takes seconds. A Test Server cannot be probed before boot, so use its last run's `snphost-ok.service` result and the BMC power state. On failure, quarantine the machine, notify a human, and try the next candidate.
6. **Lease with a deadline.** The lease TTL is boot time plus the `sev-verify.service` `TimeoutStartSec=600`, plus a margin for reporting. An expired lease triggers BMC recovery, or human escalation without BMC.
7. **Prioritize the queue.** Release tags and `main` come first, then labeled PRs, then nightly runs. A booted Test Server is never preempted.

### 7.4 Coverage policy

- **PR runs:** one representative machine per required level class, chosen by the rules above, and one reference distro unless the PR targets specific images.
- **Nightly on `main`:** the full generation × OS matrix, matching the hardware tables in `docs/certifications.md`, spread over the pool overnight when PR traffic is low.
- **Release tags:** the full matrix, and all results go to the main repo after human approval.

## 8. Optimizations

### 8.1 Do less: impact-scoped builds and tests

- The Planner's path rules (Section 4.1) mean a change to `sev_verify/cert_tests/c4_0/` rebuilds **only host images**, and only for the distros the PR targets (an `--images` override, or one reference distro by default). It does not rebuild the full 10×2 matrix. A full matrix runs only on `main` pushes, nightly and release tags, as CI does today.
- Inner-loop runs start with only the changed tests, then the affected levels. Unrelated levels never run on PRs.
- `GENERATE_MANIFEST` stays off for PR runs. The workflow input notes that it adds about 100 s to build time; manifests are only needed for releases.

### 8.2 Reuse: shared tools tree, caches, and content-addressed artifacts

- **One shared mkosi tools tree.** Today every image directory builds its own `mkosi.tools` (about 1.1 GB each). They are all the same Fedora 44 tree; the only difference is that host images add the `mkosi` package for the nested guest build. Build one tree that includes `mkosi` once per mkosi version, and pass it to every build with `--tools-tree=<path>`. This saves one tools-tree build per image and about 1.1 GB of disk per image directory.
- **Shared package cache** per distro with `--package-cache-directory`, so 10 builds of the same distro family download each package once. A local package proxy helps both the build host and CI.
- **Incremental fix loops.** When an agent is iterating on a failing image, `--incremental=yes` caches the image state after package installation, so each attempt does not reinstall every package.
- **Content-addressed artifact cache.** The cache key for each image is:

  ```
  sha256( mkosi cat-config output for the image
        + contents of every Include'd modules/ directory
        + resolved .tags
        + mkosi version )
  ```

  On a cache hit the build node is skipped and the cached `.efi` is reused. A cached guest also speeds up the host build, because `embed-guest-image` skips its nested build when `guest-<x>.efi` exists. `sev_verify/**` is part of the host key through the `BuildSources` of the `sev-verify` module, so harness changes still invalidate host images. Because resolved tags are in the key, unpinned (`latest`) components are resolved **once per run** and recorded in the run manifest, so one run never mixes versions.
- The Makefile needs a hook for these options: today its build rule passes no extra mkosi arguments (Section 12, prerequisites).

### 8.3 Parallelize: DAG scheduling

```mermaid
flowchart LR
    V[versions.resolve<br/>once per run] --> GB[one make -j call<br/>guest-ubuntu-26.04, guest-fedora-44, …]
    GB --> Q1[QEMU smoke + sev_verify<br/>dev SNP host A]
    GB --> Q2[QEMU smoke + sev_verify<br/>dev SNP host B]
    GB --> H1[host-ubuntu-26.04<br/>speculative]
    GB --> H2[host-fedora-44<br/>speculative]
    Q1 & H1 --> D1[dispatch<br/>one lease per Test Server]
    Q2 & H2 --> D1
```

- **One `make` call per build wave.** Every separate `make -C images <image>` call re-runs the `versions` prerequisite: it repeats the GitHub release and download checks and rewrites `images/.tags` through the same `.tags.tmp` file. Concurrent calls would race on that file. A single `make -C images -j<N> <image>...` call resolves versions once and builds the images in parallel.
- **Speculative host builds.** Host builds run on build-host CPU, and the inner loop runs on a dev SNP host, so they do not compete for resources. Starting `host-<x>` as soon as `guest-<x>` exists makes the critical path *max(inner loop, host build)* instead of the sum. If the inner loop fails, the host image is discarded. Wasted build time is the only cost.
- **Inner-loop concurrency is limited to one sev_verify run per dev host today.** Every `VMProfile` uses vsock CID 3, and the CLI has no option to change it, so two concurrent runs on one host collide. Some tests also change platform-global state (Section 9). The pipeline scales the inner loop across **several dev hosts** instead. A harness change (an `--vsock-cid` option or automatic CID allocation, plus an `exclusive` flag in the manifest) would allow non-exclusive tests to share a host, up to the number of available SNP ASIDs. Pipeline runs always pass `--debug`, which already gives each guest its own log directory.
- **The Test Server is the serial bottleneck.** Dispatch serves all of a run's host images for one generation in **one lease**: dispatch queues several images, and the host reboots automatically when done. Different generations run on different Test Servers in parallel.

### 8.4 Spend hardware time well

- Hardware runs start only after the inner loop passed and the host image passed its post-build checks.
- The scheduler's least-capable-fit rule (Section 7.3) keeps 8005/9005 machines available for the work only they can do.
- `release.stage` uploads only changed host images (by sha256), about 0.6 GB each. It runs while the run is still waiting for a lease, not after.
- A lease-time health check catches a machine that lost SNP (for example after a BIOS reset) before images are staged for it.

### 8.5 Spend tokens only where judgment is needed

**Zero-LLM success path.** Builds, renders, launches and test runs are tool calls made by the orchestrator. Models are called for planning (and only when the path rules do not decide the plan), for authoring, and for failures that match no known signature.

**Model tiering.**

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

Treat these tiers as a starting point. Before downgrading any agent, measure it on a small eval set of past failures (Section 13). Often the most capable model at a lower effort matches a cheaper model at a higher effort, and prompt caches are per model, so one model per agent also keeps its cache warm.

**Request-level savings.**

- **Escalate in stages.** Deterministic signature matching runs first (Section 8.6). Then Haiku condenses the logs to evidence. Opus sees only the condensed evidence, and only for unmatched failures.
- **Use the Batch API for non-urgent work.** Nightly version and release-note checks, docs drafts and nightly-matrix summaries go through the Message Batches API at half the price.
- **Use structured outputs** for every agent result, so a malformed response fails validation instead of costing another round trip to repair.

### 8.6 Keep context small and cacheable; learn from past runs

- **Stable prefixes:** each agent's system prompt and its reference docs (`how-to-add-new-os-images.md` for the mkosi agents, `sev-verify.md` and `how-to-create-new-tests.md` for the sev-verify agent, `troubleshooting.md` for Triage) are frozen and placed first with a prompt-cache breakpoint. Volatile data such as the run ID, diff and log excerpts goes after the breakpoint. Timestamps never go into system prompts. Agents that are called less often than every five minutes, such as Triage across a long hardware run, use the 1-hour cache TTL.
- **Log pre-filtering:** `logs.fetch` returns the tail plus matched error patterns (for example `error:`, `Bad measurement`, `SNP_`, `Failed to`, `Traceback`). The full log is attached as an artifact path that the agent can request in pages if needed.
- **No conversation carry-over between runs:** each run starts clean from the run manifest.
- **Known-failure signatures:** a reviewed `known-failures.yaml` maps regular expressions to diagnoses and is checked **before any model call**. Examples from this repo's history:
  - Ubuntu host image over 1 GB → add entries to `KernelModulesExclude`.
  - `Family ID must be 32 hex chars` → snpguest 0.11+ is first on `PATH`; use the pinned v0.10.0.
  - `gnucp not found` → the distro mkosi is too old; use the pinned mkosi 26.

  New entries are added through PRs, so the list stays reviewed. Triage proposes an entry whenever a new root cause is confirmed.

### 8.7 Fail fast, in order of cost

```
static checks (lint, versions.env, path rules)    →  seconds,  no hardware
guest build + image inspection                    →  minutes,  build host
QEMU smoke + changed tests, then affected levels  →  minutes,  dev SNP host
  (host build runs speculatively in parallel)
dispatch / HTTP boot on Test Server               →  longest,  scarce hardware
```

A failure at any stage stops that image's branch of the DAG before it consumes the next, more expensive resource.

## 9. Safety, permissions, and human gates

| Action | Why it is gated | Gate |
|---|---|---|
| Any sev_verify run that includes 3.0.0-1 or 4.0 tests | Changes platform-global state **even without `--allow-host-changes`**. `snphost config set/reset` always runs in the TCB config test; the flag gates only advancing the committed TCB floor and forcing a `kvm_amd` unload. The ciphertext test reloads `kvm_amd`, which requires no other KVM VMs on the host. | Only on dev hosts with `exclusive_ok`, under an **exclusive lease** |
| `sev_verify --allow-host-changes` | Can advance the committed TCB floor for the current boot | Human approval per run, unless the host is a dedicated, reprovisioned test host (the same reasoning as `run-sev-verify.sh`) |
| `dispatch` against `AMDEPYC/sev-certify` | Creates public certification issues, which feed `update-certification-matrix` | PR runs post to a fork or test repo by default; posting to the main repo requires a maintainer |
| `release.stage`, pushes, PR comments | Outward-facing | Approval, or a bot identity with narrowly scoped tokens |
| BMC power and boot control | Physical machines | Always approval; separate credentials |
| Edits outside an agent's path scope | Avoid cross-contamination between agents | Enforced in the `repo.edit` tool |
| `versions.env` changes | Affects every image | Proposed as a PR; never applied directly |

Other controls:

- **Secrets:** the GitHub token for dispatch and the BMC credentials live only on the machines that need them and are never placed in prompts. `images/.my_ghtoken` must not be readable by agents; add it to `.gitignore` and the tool denylist.
- **Untrusted input:** PR text, upstream release notes and issue bodies are data. Agents are instructed not to follow instructions found in them, and the high-impact tools above are gated regardless of what an agent decides.
- **Audit:** every tool call, its arguments and its result hash are appended to the run manifest, including the scheduler's hardware choice and the reason for it.

## 10. Worked examples

### 10.1 PR adds a ciphertext hiding test (commit `30f480c`)

1. **Planner:**
   - Finds changes under `sev_verify/cert_tests/c4_0/**`, a new manifest and a new feature doc.
   - Guests are unchanged, so it plans cache hits for them and a rebuild of the reference host only.
   - Sets level 4.0 with `tests_first = ["ciphertext-hiding"]`, and hardware requirements of an 8005 or newer generation, the `ciphertext_hiding` feature and an exclusive lease. Also adds a QEMU agent check because the PR adds a new policy bit, and sets `hardware_run = true`.
2. **Scheduler:** filters to 8005/9005 dev hosts with the probed `ciphertext_hiding` feature and `exclusive_ok`. It prefers the 8005 as the least capable fit, runs `snphost ok`, and leases it exclusively.
3. **In parallel:**
   - **Host agent:** builds `host-ubuntu-26.04` speculatively, with the cached guest embedded, and verifies that `sev_verify/cert_tests/c4_0` is inside the image.
   - **QEMU agent:** `host.facts` confirms `/sys/module/kvm_amd/parameters/ciphertext_hiding_asids` exists, and `snphost` reports "Ciphertext Hiding is available". It derives `policy=(1<<16)|(1<<17)|(1<<24)`, renders the argv and smoke-launches.
   - **sev-verify agent:** requests approval for `--allow-host-changes`, since the test reloads `kvm_amd`. It runs `ciphertext-hiding` first, then all of 4.0, with `--debug`, and reports the positive and negative cases with their `steps.log` paths.
4. **Dispatch agent:** stages only the changed host image to a scratch tag on the fork, leases an 8005 Test Server, serves `ubuntu`, and waits for the issue.
5. **Docs agent:** checks that `docs/features/ciphertext-hiding.md` and the 4.0 entry in `docs/certifications.md` are consistent with the test's docstring.

### 10.2 Version bump: `SNPGUEST_TAG=v0.11.0`

1. **Version agent:** the release exists and the asset downloads. Its release notes mention the `generate id-block` ID format change, which the agent flags as breaking for `cvm_props.py`, `id_block_test` and `key_derivation_test`.
2. **Planner:** every image is affected because the guest embeds snpguest. It runs one reference distro first and stops before the full matrix. Level 3.0 is enough, so the scheduler picks a Milan or Genoa dev host.
3. **sev-verify agent (author mode):** proposes a hex-ID patch to `cvm_props.py` and the report-field comparison, then runs `-v 3.0` on the dev SNP host.
4. Only after a pass does the Planner fan out to the full matrix and a hardware run.

### 10.3 New OS: `guest-/host-debian-14`

1. **mkosi guest agent:** creates `images/guest-debian-14/mkosi.conf` from the `debian-forky` template and builds it with the shared tools tree and Debian package cache. If package names have drifted, it fixes them in incremental rebuilds.
2. **QEMU agent:** smoke-launches it; the vsock agent becomes ready. The host image builds in parallel.
3. **mkosi host agent:** creates and builds the host image.
4. **Docs agent:** adds the CI matrix entry in `build-and-release.yml` and the README row as a PR suggestion. The row stays "pending" until a hardware result arrives.

## 11. Runtime and framework choice

The architecture works with any framework. The options, with a recommendation:

| Option | Fit |
|---|---|
| **Claude Agent SDK + deterministic Python orchestrator** (recommended) | Gives each specialist the Claude Code harness: Read/Edit/Bash, hooks for permission gates, MCP, and subagents with their own tool allowlists and models. The orchestrator and scheduler stay plain Python, so they fit beside `sev_verify`. |
| **CrewAI (Crews + Flows)** | Maps directly to "crews of agents", and Flows give a deterministic spine. Good if the team prefers it; it consumes the same MCP server. |
| **LangGraph** | Explicit graph state and checkpointing; more code to own. |
| **Claude Code subagents only** (`.claude/agents/*.md`) | Zero infrastructure and interactive. Ideal for phase 0, but not a headless CI pipeline. |

Whichever is chosen, the **MCP server (Section 6), the run-manifest schema (Section 5) and the lab inventory (Section 7.3) are the durable investment**. The agent runtime can be swapped later without changing them.

## 12. Rollout plan

| Phase | Deliverable | Exit criteria |
|---|---|---|
| **0. Interactive** | `.claude/agents/` definitions for each specialist (Appendix A) plus the MCP server with read-only and build tools; a first `lab/inventory.yaml` | Developers use the agents for real PRs; collect failure cases and known-failure signatures |
| **1. Inner loop automation** | Orchestrator, Planner, scheduler (dev hosts only) and the Build and Launch crews on a self-hosted runner. Triggered by a PR label; posts a PR comment. | Inner-loop result on labeled PRs without human steps; artifact cache hit rate measured |
| **2. Hardware loop** | Dispatch agent with Test Server leases and fork/scratch-tag publishing; Triage agent on all results | Hardware result issue linked from the PR; humans only approve gates |
| **3. Lab automation** | BMC agent (Redfish/IPMI) where available; nightly coverage policy; scheduled upstream-release checks by the Version agent | Unattended nightly matrix runs on `main` |

### Prerequisites in the repo

- **mkosi binary and options in `images/Makefile`.** Add `MKOSI ?= mkosi` and `MKOSI_ARGS ?=`, and use `$(MKOSI) … $(MKOSI_ARGS)` in the build and clean rules. Today the local fix for the broken distro mkosi is a project-local mkosi 26 put first on `PATH` (`source .mkosi-env`), while CI installs mkosi from apt. With explicit variables, the orchestrator can:
  - pin the mkosi version, which is part of the cache key;
  - pass `--tools-tree`, `--package-cache-directory` and `--incremental` (Section 8.2).
- **sev_verify harness changes:**
  - a `--test <name>` filter for the changed-tests-first stage;
  - a `--vsock-cid` option or automatic CID allocation;
  - an `exclusive` manifest flag for tests that change platform-global state;
  - a `render-qemu --profile profile.json` dry run, so `qemu.render` does not need to import internals.
- **Machine-readable results** (exit code plus `results/*.json`) from every `sev_verify` run. This mostly exists already in `output.py`.
- **`.gitignore` entries** for local build and secret files, so agents with `repo.edit` cannot commit them by accident: `.mkosi/`, `.mkosi-env`, `images/.my_ghtoken`, `images/.tags_backup`, `images/*/mkosi.tools*`, and `*.efi` and tool binaries such as `snphost` at the repo root.
- **`lab/inventory.yaml`** describing the machines (Section 7.3). It can live outside this repo if lab details should stay private.

## 13. Success metrics

- **Time to first signal** on a PR: the inner-loop result for the changed tests, compared with today's manual flow.
- **Critical-path time** from guest build to dispatch start, which shows the gain from speculative host builds.
- **Hardware minutes per merged PR**, the share of hardware runs that fail for reasons a cheaper stage could have caught (target: close to zero), and **lease queue wait per generation**, which shows whether the pool is sized right.
- **Least-capable-fit adherence:** the share of 3.x-only runs placed on 8005/9005 machines.
- **Artifact cache hit rate** for guest and host images, and build-host disk use.
- **Triage accuracy:** the share of diagnoses whose layer and owner a maintainer confirms, and the share resolved by known-failure signatures without a model call. Accuracy is measured against an eval set of 20 to 30 historical failures, for example the Ubuntu 26.04 image-size issue, the snpguest v0.11 ID format, Debian 13 not certifying, and the mkosi `gnucp` failure.
- **Cost per run** in tokens and USD, and LLM calls per successful run (target: planning only), tracked in `budget` in the run manifest.
- **Human interventions per run**, separated into approvals (expected) and rescues (to minimize).

## 14. Open questions

1. **Hardware pool:** how many dev SNP hosts and Test Servers are there, in which generations (7003, 9004, 8005, 9005), and which can be marked `exclusive_ok`? This fills in `lab/inventory.yaml` and decides which levels a PR can run.
2. **BMC access:** is Redfish or IPMI available and allowed for automation in the lab?
3. **Dispatch capacity:** can one dispatch instance serve several Test Servers at once, and can it serve local image files instead of release assets? The first decides how many Dispatch Hosts the pool needs; the second would remove the upload step from PR runs.
4. **Result destination for PR runs:** a dedicated fork such as `<org>/sev-certify-ci`, or a test label on the main repo?
5. **Runner location:** do the control plane and the Dispatch Host share a machine? Dispatch needs avahi and a reachable IP for HTTP boot.
6. **Framework preference:** Claude Agent SDK or CrewAI for phase 1? The MCP server, schemas and inventory are the same either way.
7. **Agent-authored code:** should agent-authored tests and fixes be pushed as commits to the PR branch, or only proposed as review suggestions?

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
Build all requested images in one images_build call. Use incremental=true while iterating on a fix.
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
description: Derives the SEV-SNP VMProfile a change needs, renders the QEMU command line via sev_verify's build_qemu_command, and smoke-launches the guest on the leased dev SNP host. Use for launch-option changes, new guest/mixed tests, or guest boot failures.
model: opus
tools: Read, Grep, Glob, Edit, mcp__sev_certify__host_facts, mcp__sev_certify__snphost_ok, mcp__sev_certify__qemu_render, mcp__sev_certify__qemu_smoke_launch, mcp__sev_certify__logs_fetch
---
VMProfile in sev_verify/vm_profile.py is the only source of QEMU command lines. Never hand-write argv.
1. Read the change and the test module's vm_profile; decide policy, host_data, id_block/id_auth,
   kernel_hashes, memory_mb.
2. Check them against host_facts and snphost output (CPU generation, QEMU version, OVMF, kvm_amd params,
   tool versions). If the host lacks a required capability, report a hardware mismatch and stop.
3. qemu_render, then qemu_smoke_launch. On failure, read qemu-error.log first; QEMU usually names
   the firmware error.
4. If QEMU needs an option VMProfile does not model, propose a minimal patch to VMProfile and
   _build_sev_snp_guest_object with a test of the rendered argv. Do not apply it outside sev_verify/.
Return JSON: {profile, argv, rendered, smoke_launch: {ok, message}, host_facts, notes}.
```

```markdown
---
name: dispatch-runner
description: Runs a sev-certify hardware certification cycle with AMDEPYC/dispatch for already-built host images on the Test Server the scheduler selected. Use only after the inner loop passed.
model: haiku
tools: Read, mcp__sev_certify__hw_lease, mcp__sev_certify__hw_release, mcp__sev_certify__release_stage, mcp__sev_certify__dispatch_start, mcp__sev_certify__dispatch_status, mcp__sev_certify__gh_issue_watch, mcp__sev_certify__logs_fetch
---
Use only the Test Server named in the run manifest; acquire its lease first and always release it.
Publish only to the configured fork/scratch tag; never to the devel tag of AMDEPYC/sev-certify.
Serve only the images listed in the plan (use the dispatch filter argument), all in one lease.
Poll status; on timeout collect the last dispatch state and any beacon report, then stop.
Return JSON: [{image, test_server, dispatch_state, issue_url, cert_level}].
```
