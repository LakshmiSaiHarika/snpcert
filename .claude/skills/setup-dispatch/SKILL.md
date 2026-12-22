---
name: setup-dispatch
description: Set up the AMDEPYC/dispatch tool inside the project (in <repo>/.dispatch, no root) and run it against the images, repository and release the user wants, so a Test Server can HTTP boot the sev-certify host images and post certification results as GitHub issues. It installs the release pinned by DISPATCH_TAG in versions.env (or the latest), checks the Dispatch Host prerequisites, previews which images a filter selects and starts dispatch. Use when someone wants to run a certification, set up a Dispatch Host, test only some OS images, serve images from a fork or a versioned release, or asks for the HTTP boot URL.
---

# Set up and run dispatch for sev-certify

[dispatch](https://github.com/AMDEPYC/dispatch) runs on the **Dispatch Host**. It serves the `host-*.efi` images of a sev-certify release over HTTP boot to the **Test Server** (the SEV-SNP EPYC machine), receives the results from `beacon` inside the images and files them as GitHub issues in the same repository. The manual steps are in `docs/how-to-generate-certs.md`; these scripts automate them.

All commands run from the repo root. The scripts are in `.claude/skills/setup-dispatch/scripts/`.

## 1. Install dispatch into the project

```bash
.claude/skills/setup-dispatch/scripts/setup-dispatch.sh
```

The script:
1. Picks the release: `DISPATCH_TAG` from `versions.env` (the release validated with the images), or the latest upstream release if it is empty. `--latest` installs the latest release anyway; `--tag vX.Y.Z` installs a specific one. If the user asks for "the latest dispatch" and it differs from `DISPATCH_TAG`, tell them the pin is what the images are validated with, and install what they ask for.
2. Downloads `dispatch-linux-x86_64` into `<repo>/.dispatch/`, checks its sha256 against the digest GitHub lists for the release asset, and records the tag in `.dispatch/TAG`. Running it again switches releases in place; a tag that is already installed is skipped unless `--force` is passed. Only Linux x86_64 binaries are published; on other hosts, dispatch must be built from source.
3. Reports the Dispatch Host prerequisites:
   - **GitHub auth**: `gh auth login` or `GITHUB_TOKEN`. The token needs read access to releases and write access to issues of the target repo (fine-grained: Contents read, Issues read/write; classic: `repo`). `gh auth login` is interactive, so ask the user to run `! gh auth login -h github.com -w -p https` themselves.
   - **avahi-daemon** must be running: dispatch registers itself over mDNS, which is how `beacon` in the images finds it. The Test Server must be on the same network segment.
   - If something is missing, show the user the printed install or `systemctl` command and **ask before running it**; it changes their system.

`.dispatch/` is in `.gitignore`.

## 2. Turn the user's request into dispatch attributes

| Attribute | Option | Default | Notes |
|---|---|---|---|
| Images | `filter...` | all images | Substring match on asset names, any filter matches. `ubuntu` selects every Ubuntu image, `ubuntu-25` selects 25.04 and 25.10, `host-fedora-44.efi` selects exactly one |
| Repository owner | `--owner` | `AMDEPYC` | Use the user's account or org for a fork; images are downloaded from it **and** issues are filed there |
| Repository | `--repo` | `sev-certify` | Issues must be enabled in it |
| Release | `--tag` | `devel` | `devel` = latest build of `main`; `v3.0.0-1` etc. = versioned releases (`gh release list --repo <owner>/<repo>`) |
| Bind address | `--bind` | `0.0.0.0:8080` | Change the port if 8080 is taken |
| HTTP path | `--path` | `/dispatch` | Part of the HTTP boot URL |

The available image names are listed in the release, for example `host-ubuntu-26.04.efi`, `host-rocky-10.efi`, `host-opensuse-16.0.efi`. Only `host-*` images are dispatch-enabled; each embeds the matching guest image. Posting results to `AMDEPYC/sev-certify` creates a public issue there, so confirm the owner/repo with the user before starting a run against it.

Behind a proxy, export `HTTP_PROXY`/`HTTPS_PROXY` before running; they are passed through.

## 3. Preview the queue

```bash
.claude/skills/setup-dispatch/scripts/run-dispatch.sh --list [--owner O] [--repo R] [--tag T] [filter...]
```

This lists the images the filters select, in the order dispatch boots them, without starting anything. If nothing matches, it prints the available images. Show the queue to the user and confirm it is what they want.

## 4. Start dispatch

dispatch is an interactive terminal UI (press `q` to quit), and the Bash tool has no terminal. Choose one:

- **tmux (preferred when running it for the user)**:
  ```bash
  .claude/skills/setup-dispatch/scripts/run-dispatch.sh --tmux [options] [filter...]
  ```
  This starts dispatch in a detached tmux session on its own socket, so it inherits `GITHUB_TOKEN` and proxy variables without putting them on a command line. The user attaches with `tmux -L dispatch attach -t dispatch`. You can check progress with `tmux -L dispatch capture-pane -p -t dispatch`.
- **The user's own terminal**: run with `--print` and give the user the printed command to run.

Every mode first checks GitHub access, the release and the filters, that issues are enabled, that dispatch is installed, that avahi-daemon is running and that the port is free. It then prints the **HTTP boot URL** for each of the host's IPv4 addresses, e.g. `http://10.0.0.5:8080/dispatch`. Some boot menus require the URL to end in `.efi`; append `?foo.efi` in that case.

## 5. Boot the Test Server

Tell the user to:
1. Enable SEV-SNP in the BIOS/UEFI (see "Test Server Setup" in `docs/how-to-generate-certs.md`).
2. Set the HTTP boot URL printed above and put HTTP boot first in the boot order, so every queued image runs back to back.
3. Power on the server. Each image goes ⏳ → 📌 → 📥 → ⚡ → 📝 → 🏁; at 🏁 the issue is in `<owner>/<repo>`. When the queue is empty, dispatch powers the server off.

To list the issues filed: `gh issue list --repo <owner>/<repo> --limit 10`.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `cannot read release '<tag>'` | Wrong owner/repo/tag, or the token can't read the repo. Run `gh release list --repo <owner>/<repo>`. A fork has no `devel` release until its `build-images` workflow has run |
| `no image matches the filters` | Filters are substrings of asset names; use the printed list of available images |
| `issues are disabled` | Enable Issues in the repo settings (common on new forks) |
| `avahi-daemon is not running` / dispatch exits with a D-Bus error | `sudo systemctl enable --now avahi-daemon` (ask first) |
| `port 8080 is already in use` | Another dispatch is running (`tmux -L dispatch ls`) or another service uses the port; pass `--bind 0.0.0.0:<port>` and use that port in the HTTP boot URL |
| Image stays at 📌/📥 | The Test Server can't reach the Dispatch Host on that port: check the firewall (`sudo firewall-cmd --add-port=8080/tcp` / `sudo ufw allow 8080/tcp`) |
| Image stays at ⚡, no issue filed | `beacon` couldn't find dispatch over mDNS, or the run failed. Check that both machines are on the same network segment, and see `docs/troubleshooting.md` |
| `checksum mismatch` during setup | The download was corrupted or altered; re-run `setup-dispatch.sh --force` and do not use the binary if it persists |

## Report back

Tell the user:
- the dispatch release installed and why (`DISPATCH_TAG`, latest, or requested), and whether it differs from `DISPATCH_TAG`
- any missing prerequisites and the command to fix them
- the owner/repo/tag and the queued images
- the HTTP boot URL to set on the Test Server
- how to attach to, check and stop dispatch (if started in tmux), or the command to run themselves
