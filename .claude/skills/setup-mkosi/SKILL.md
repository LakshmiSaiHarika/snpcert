---
name: setup-mkosi
description: Set up the mkosi version sev-certify CI builds with, locally inside the project (in <repo>/.mkosi, no root, no system changes), so new users can build images with `make -C images <image>`. It detects the CI version, installs that upstream release, activates it on PATH and checks it. Use when someone is getting started building images, asks which mkosi version to use, sees `mkosi --version` mismatch, or hits mkosi errors such as "gnucp not found", user namespace or AppArmor failures, or unknown config keys.
---

# Set up mkosi locally for sev-certify

The goal is to run the **same mkosi release that CI builds with**, installed **inside this project** so nothing on the system changes. `images/Makefile` calls plain `mkosi`, so the local copy just has to come first on `PATH`. Never hardcode a path in the Makefile.

All commands run from the repo root. The scripts are in `.claude/skills/setup-mkosi/scripts/`.

## 1. Check the current state

```bash
.claude/skills/setup-mkosi/scripts/check-mkosi.sh
```

It prints:
- **CI version**: the source of truth, from the `Install dependencies` step of `.github/workflows/build-and-release.yml`. CI currently switches apt to an Ubuntu series (for example `resolute`) and runs `apt install mkosi`. The script looks up that series' mkosi package on Launchpad, so `26-3` becomes **26**. If a workflow ever pins mkosi explicitly (a `systemd/mkosi@vX` ref or `MKOSI_VERSION=`), the script uses that pin instead.
- **Docs version**: `MKOSI_VERSION=` in `docs/how-to-add-new-os-images.md`. This can lag behind CI. If they differ, use CI and tell the user the docs are stale.
- **Every `mkosi` on PATH**, plus the one `sudo` resolves.
- A `RESULT:` line:

| Result | Meaning | Next step |
|---|---|---|
| `OK` | The mkosi on PATH matches CI | Step 4 (verify) |
| `MISSING` / `MISMATCH` | No mkosi, or the wrong version | Step 2. If `.mkosi/` already exists, the user may only need `source .mkosi-env` |
| `PARTIAL` | The user's PATH is fine, sudo is not | Fine for `make` (it runs unprivileged). Only matters for `sudo` builds, see step 3 |
| `UNKNOWN` | CI version not found (offline, or the workflow changed) | Read the workflow, confirm the version with the user, then pass `--version` in step 2 |

## 2. Install it into the project

```bash
.claude/skills/setup-mkosi/scripts/setup-mkosi.sh
```

The script:
1. Reads the CI version from `check-mkosi.sh --ci-version`. Pass `--version 26` to override.
2. Checks host prerequisites and exits with a distro-specific install command if any are missing. Images use `ToolsTree=default` with a **Fedora 44** tools tree (`modules/build/common/mkosi.conf`), so mkosi downloads its own build tools. The host only needs `git`, `python3` ≥ 3.9, `dnf`/`dnf5` (to bootstrap the tools tree), `newuidmap` and `systemd-container`.
   - If any are missing, show the user the printed `sudo apt/dnf/zypper install …` line and **ask before running it**; it changes their system.
3. Fetches upstream tag `v<version>` (shallow) into `<repo>/.mkosi/`. Running it again switches versions in place. It refuses to touch a checkout that has local changes.
4. Checks that `.mkosi/bin/mkosi --version` matches, then writes `<repo>/.mkosi-env`.

`.mkosi/` and `.mkosi-env` are in `.gitignore`.

## 3. Activate it

```bash
source .mkosi-env      # once per shell; safe to repeat
mkosi --version        # expect the CI version
```

Commands run in the Bash tool don't share shell state, so prefix each build command with the activation:
`source .mkosi-env && make -C images <image>`.

Builds run unprivileged, so `make` needs no `sudo`. If the user really wants to run under `sudo` (as CI does), either:
- keep it local: `sudo env PATH="$PATH" make -C images <image>`, or
- make it system-wide (ask first): `setup-mkosi.sh --system`. This also symlinks `/usr/local/bin/mkosi`, which comes before `/usr/bin` in both the normal PATH and sudo's `secure_path`.

## 4. Check that it works

```bash
source .mkosi-env
make -C images versions          # resolves component tags into images/.tags
(cd images && mkosi --image-id=guest-ubuntu-26.04 -C guest-ubuntu-26.04 --env-file=../.tags summary)
```

`summary` parses all config without building, so it quickly catches config keys that this mkosi version doesn't know. Before starting a real build, tell the user that the first build downloads the Fedora tools tree and takes a while. Then run `make -C images guest-<distro>-<release>` (`make -C images list` shows the targets).

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `/usr/bin/gnucp not found` | A distro mkosi 25.x is running on Ubuntu 25.10+ (uutils coreutils). Run `source .mkosi-env` so the CI version (≥ 26) is used. |
| `Permission denied` / `unshare` / user namespace errors on Ubuntu | AppArmor restricts unprivileged user namespaces. See "Ubuntu: AppArmor + mkosi" in `images/README.md`. For a per-binary profile, use the real path `<repo>/.mkosi/bin/mkosi`, not `/usr/bin/mkosi`. |
| `Unknown setting` / config parse errors | The wrong mkosi is running. Check `command -v mkosi` and re-run `check-mkosi.sh`. |
| `SNPGUEST_TAG ... unset` from `mkosi.build` | mkosi ran without `--env-file=../.tags`. Use the `make` targets, or run `make -C images versions` first. |
| `setup-mkosi.sh`: "has local changes" | Someone edited `.mkosi/`. Ask before discarding (`git -C .mkosi status`). |
| Leftover `tools/`, `mkosi.tools/` in an image dir | These are tools-tree caches and safe to remove. Use the `clean-mkosi` skill (`clean-mkosi.sh --tools`), which also removes build output. |

## Report back

Tell the user:
- the CI version and where it came from
- what was installed (`<repo>/.mkosi`, and `/usr/local/bin` if `--system` was used)
- that they need to `source .mkosi-env` in each new shell
- whether `summary` succeeded
- whether `docs/how-to-add-new-os-images.md` still names an older version, if so (offer to update it, don't change it unasked)
