#!/usr/bin/env bash
# Install the AMDEPYC/dispatch release sev-certify images are validated with
# into <repo>/.dispatch (project-local, no root needed), verify its sha256
# against the GitHub release, and report the Dispatch Host prerequisites.
#
# Usage: setup-dispatch.sh [--tag TAG | --latest] [--force] [repo-root]
#   --tag TAG  install dispatch TAG instead of DISPATCH_TAG from versions.env
#   --latest   install the latest upstream release, ignoring versions.env
#   --force    download again even if TAG is already installed
set -euo pipefail

UPSTREAM=AMDEPYC/dispatch
ASSET=dispatch-linux-x86_64
TAG=""
LATEST=0
FORCE=0
while [ $# -gt 0 ]; do
	case "$1" in
		--tag) TAG="$2"; shift 2;;
		--latest) LATEST=1; shift;;
		--force) FORCE=1; shift;;
		-h|--help) sed -n '2,10p' "$0"; exit 0;;
		-*) echo "unknown option: $1" >&2; exit 1;;
		*) break;;
	esac
done
ROOT="${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
DEST="$ROOT/.dispatch"
BIN="$DEST/$ASSET"

# Same lookup as latest_release in images/Makefile: the /releases/latest
# redirect needs no token and is not subject to the API rate limit.
latest_release() {
	curl -sfI -o /dev/null -w '%{redirect_url}' "https://github.com/$UPSTREAM/releases/latest" \
		| sed -n 's|.*/releases/tag/||p'
}

# 1. Release to install: --tag > --latest > DISPATCH_TAG in versions.env > latest
pinned=$(sed -n 's/^DISPATCH_TAG=//p' "$ROOT/versions.env" 2>/dev/null || true)
if [ -n "$TAG" ]; then
	source="requested with --tag"
elif [ "$LATEST" = 1 ]; then
	TAG=$(latest_release)
	source="latest upstream release"
elif [ -n "$pinned" ]; then
	TAG=$pinned
	source="DISPATCH_TAG in versions.env"
else
	TAG=$(latest_release)
	source="latest upstream release (DISPATCH_TAG is empty)"
fi
if [ -z "$TAG" ]; then
	echo "error: could not resolve the latest $UPSTREAM release; check access to github.com or pass --tag" >&2
	exit 2
fi
echo "==> dispatch $TAG  [$source]"
if [ -n "$pinned" ] && [ "$TAG" != "$pinned" ]; then
	echo "    note: versions.env pins DISPATCH_TAG=$pinned, the release validated with the images"
fi

# 2. Upstream only publishes a Linux x86_64 binary
if [ "$(uname -s)-$(uname -m)" != "Linux-x86_64" ]; then
	echo "error: $UPSTREAM only publishes $ASSET; build it from source on $(uname -s)-$(uname -m):" >&2
	echo "    https://github.com/$UPSTREAM" >&2
	exit 1
fi

# 3. Download into <repo>/.dispatch, verified against the release asset digest
if [ "$FORCE" = 0 ] && [ -x "$BIN" ] && [ "$(cat "$DEST/TAG" 2>/dev/null)" = "$TAG" ]; then
	echo "==> $TAG is already installed at $BIN"
else
	mkdir -p "$DEST"
	tmp=$(mktemp "$DEST/.download.XXXXXX")
	trap 'rm -f "$tmp"' EXIT
	url="https://github.com/$UPSTREAM/releases/download/$TAG/$ASSET"
	echo "==> Downloading $url"
	if ! curl -fsSL -o "$tmp" "$url"; then
		echo "error: cannot download $url; check that release $TAG exists and has $ASSET" >&2
		exit 1
	fi

	api="repos/$UPSTREAM/releases/tags/$TAG"
	jq_digest=".assets[] | select(.name == \"$ASSET\") | .digest // empty"
	digest=$(gh api "$api" --jq "$jq_digest" 2>/dev/null \
		|| curl -fsS "https://api.github.com/$api" 2>/dev/null | python3 -I -c '
import json, sys
print(next((a.get("digest") or "" for a in json.load(sys.stdin)["assets"] if a["name"] == sys.argv[1]), ""))
' "$ASSET" 2>/dev/null || true)
	if [ -n "$digest" ]; then
		got="sha256:$(sha256sum "$tmp" | cut -d' ' -f1)"
		if [ "$got" != "$digest" ]; then
			echo "error: checksum mismatch for $ASSET $TAG: got $got, release lists $digest" >&2
			exit 1
		fi
		echo "==> Verified $digest"
	else
		echo "==> warning: could not read the release asset digest; checksum not verified" >&2
	fi

	chmod 0755 "$tmp"
	if ! "$tmp" --help >/dev/null 2>&1; then
		echo "error: the downloaded $ASSET does not run on this host" >&2
		exit 1
	fi
	mv -f "$tmp" "$BIN"
	trap - EXIT
	echo "$TAG" > "$DEST/TAG"
	echo "==> Installed $BIN"
fi

# 4. Dispatch Host prerequisites (see docs/how-to-generate-certs.md)
echo
echo "Dispatch Host prerequisites:"
missing=()
if command -v gh >/dev/null; then
	if [ -n "${GITHUB_TOKEN:-}" ]; then
		echo "  ok    GitHub auth: GITHUB_TOKEN is set"
	elif gh auth status >/dev/null 2>&1; then
		echo "  ok    GitHub auth: gh is logged in"
	else
		echo "  FAIL  GitHub auth: run 'gh auth login -h github.com -w -p https' or set GITHUB_TOKEN"
	fi
else
	echo "  FAIL  gh (GitHub CLI) is not installed"
	missing+=(gh)
fi
if systemctl is-active --quiet avahi-daemon 2>/dev/null || pgrep -x avahi-daemon >/dev/null 2>&1; then
	echo "  ok    avahi-daemon is running"
elif command -v avahi-daemon >/dev/null; then
	echo "  FAIL  avahi-daemon is installed but not running: sudo systemctl enable --now avahi-daemon"
else
	echo "  FAIL  avahi-daemon is not installed"
	missing+=(avahi-daemon)
fi
if [ ${#missing[@]} -gt 0 ]; then
	. /etc/os-release 2>/dev/null || true
	case " ${ID:-} ${ID_LIKE:-} " in
		*" debian "*|*" ubuntu "*) echo "  install: sudo apt install -y ${missing[*]}";;
		*" fedora "*|*" rhel "*|*" centos "*) echo "  install: sudo dnf install -y ${missing[*]}";;
		*" suse "*|*" opensuse "*) echo "  install: sudo zypper install -y ${missing[*]}";;
	esac
fi

echo
echo "Preview the images a run would queue, then start dispatch:"
echo "    .claude/skills/setup-dispatch/scripts/run-dispatch.sh --list [filter...]"
echo "    .claude/skills/setup-dispatch/scripts/run-dispatch.sh [filter...]"
