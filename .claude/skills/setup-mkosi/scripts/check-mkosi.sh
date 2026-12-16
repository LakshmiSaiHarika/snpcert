#!/usr/bin/env bash
# Report the mkosi version sev-certify CI builds with, the version the docs
# mention, and every mkosi found on PATH (for the user and for sudo).
#
# Usage: check-mkosi.sh [--ci-version] [repo-root]
#   --ci-version  print only the CI mkosi version (e.g. "26") and exit
# Exit status: 0 = the mkosi first on PATH matches CI, 1 = mismatch or missing,
#              2 = the CI version could not be determined.
set -uo pipefail

CI_ONLY=0
if [ "${1:-}" = "--ci-version" ]; then
	CI_ONLY=1
	shift
fi
ROOT="${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
WORKFLOW="$ROOT/.github/workflows/build-and-release.yml"
DOC="$ROOT/docs/how-to-add-new-os-images.md"

# "26-3" -> "26", "1:25.3-5ubuntu2" -> "25.3", "mkosi 26~devel" -> "26"
normalize() { sed -E 's/^mkosi //; s/^[0-9]+://; s/^v//; s/[-~+].*$//'; }

ci_version=""
ci_source=""

# 1. An explicit pin in any workflow (pipx/pip git URL, action ref, MKOSI_VERSION=)
pin=$(grep -rhoE '(systemd/mkosi(\.git)?@v?[0-9][0-9.]*|MKOSI_VERSION=v?[0-9][0-9.]*)' \
	"$ROOT/.github/workflows" 2>/dev/null | head -n1)
if [ -n "$pin" ]; then
	ci_version=$(printf '%s\n' "${pin##*[@=]}" | normalize)
	ci_source="pinned in workflow ($pin)"
fi

# 2. Otherwise: the Ubuntu series CI switches apt to, looked up on Launchpad
if [ -z "$ci_version" ] && [ -f "$WORKFLOW" ]; then
	codename=$(grep -oE "s/noble/[a-z]+/g" "$WORKFLOW" | head -n1 | cut -d/ -f3)
	if [ -n "$codename" ]; then
		ci_source="apt package from Ubuntu '$codename'"
		lp=$(curl -fsS --max-time 20 \
			"https://api.launchpad.net/1.0/ubuntu/+archive/primary?ws.op=getPublishedSources&source_name=mkosi&exact_match=true&status=Published&distro_series=https://api.launchpad.net/1.0/ubuntu/$codename" \
			2>/dev/null)
		if [ -n "$lp" ]; then
			pkg=$(printf '%s' "$lp" | python3 -I -c '
import json, sys
entries = json.load(sys.stdin).get("entries", [])
# Prefer -updates/-security over the release pocket
order = {"Security": 0, "Updates": 1, "Release": 2}
entries.sort(key=lambda e: order.get(e.get("pocket"), 9))
print(entries[0]["source_package_version"] if entries else "")
' 2>/dev/null)
			[ -n "$pkg" ] && ci_version=$(printf '%s\n' "$pkg" | normalize) \
				&& ci_source="$ci_source (package $pkg)"
		else
			ci_source="$ci_source (Launchpad lookup failed: offline?)"
		fi
	fi
fi

if [ "$CI_ONLY" = 1 ]; then
	[ -z "$ci_version" ] && { echo "error: could not determine CI mkosi version: ${ci_source:-no install step found}" >&2; exit 2; }
	echo "$ci_version"
	exit 0
fi

doc_version=$(grep -oE 'MKOSI_VERSION=v?[0-9][0-9.]*' "$DOC" 2>/dev/null | head -n1 | cut -d= -f2 | normalize)

echo "CI mkosi version:   ${ci_version:-unknown}  [${ci_source:-no install step found}]"
echo "Docs mkosi version: ${doc_version:-not found}  [$DOC]"
if [ -n "$ci_version" ] && [ -n "$doc_version" ] && [ "$ci_version" != "$doc_version" ]; then
	echo "  note: docs are out of date; CI is the source of truth"
fi
echo

echo "mkosi on user PATH:"
found=0
while read -r bin; do
	[ -z "$bin" ] && continue
	found=1
	ver=$("$bin" --version 2>/dev/null | normalize)
	echo "  $bin -> $(readlink -f "$bin")  (mkosi ${ver:-?})"
done < <(type -ap mkosi 2>/dev/null | awk '!seen[$0]++')
[ "$found" = 0 ] && echo "  (none)"

# sudo resets PATH to secure_path, so `sudo mkosi` / `sudo make` may pick a different binary
sudo_bin=$(sudo -n sh -c 'command -v mkosi' 2>/dev/null || true)
if [ -n "$sudo_bin" ]; then
	sudo_ver=$(sudo -n "$sudo_bin" --version 2>/dev/null | normalize)
	echo "mkosi under sudo:   $sudo_bin  (mkosi ${sudo_ver:-?})"
fi
echo

active=$(command -v mkosi 2>/dev/null || true)
active_ver=""
[ -n "$active" ] && active_ver=$(mkosi --version 2>/dev/null | normalize)

if [ -z "$ci_version" ]; then
	echo "RESULT: UNKNOWN - could not determine the CI mkosi version"
	exit 2
elif [ -z "$active" ]; then
	echo "RESULT: MISSING - install mkosi $ci_version"
	exit 1
elif [ "$active_ver" != "$ci_version" ]; then
	echo "RESULT: MISMATCH - '$active' is mkosi $active_ver, CI uses $ci_version"
	exit 1
elif [ -n "$sudo_bin" ] && [ "$sudo_ver" != "$ci_version" ]; then
	echo "RESULT: PARTIAL - user PATH is OK, but sudo resolves mkosi $sudo_ver"
	exit 1
fi
echo "RESULT: OK - mkosi $active_ver matches CI"
