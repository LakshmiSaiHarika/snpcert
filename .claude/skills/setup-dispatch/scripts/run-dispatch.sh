#!/usr/bin/env bash
# Run the project-local dispatch (installed by setup-dispatch.sh) against the
# chosen owner/repo/release and image filters, after checking that the run can
# work: GitHub auth, release and matching images, issues enabled, avahi-daemon
# running and the HTTP boot port free. Prints the HTTP boot URL to set on the
# Test Server.
#
# Usage: run-dispatch.sh [options] [filter...]
#   -o, --owner OWNER  owner of the images and of the issues created (default: AMDEPYC)
#   -r, --repo REPO    repository (default: sev-certify)
#   -t, --tag TAG      release to serve images from (default: devel)
#   -b, --bind ADDR    address:port for the HTTP boot server (default: 0.0.0.0:8080)
#   -p, --path PATH    HTTP boot path (default: /dispatch)
#   --list             only list the images the filters select; don't start dispatch
#   --print            run the checks, then print the dispatch command instead of running it
#   --tmux             start dispatch in a detached tmux session (socket and session "dispatch")
#   filter...          select images whose asset name contains any filter (default: all),
#                      e.g. "ubuntu", "host-fedora-44", "rocky debian-13"
# GitHub auth comes from GITHUB_TOKEN or `gh auth token`; HTTP(S)_PROXY are passed through.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
BIN="$ROOT/.dispatch/dispatch-linux-x86_64"
SESSION=dispatch
OWNER=AMDEPYC
REPO=sev-certify
TAG=devel
BIND=""
HTTP_PATH=""
MODE=run
while [ $# -gt 0 ]; do
	case "$1" in
		-o|--owner) OWNER="$2"; shift 2;;
		-r|--repo) REPO="$2"; shift 2;;
		-t|--tag) TAG="$2"; shift 2;;
		-b|--bind) BIND="$2"; shift 2;;
		-p|--path) HTTP_PATH="$2"; shift 2;;
		--list) MODE=list; shift;;
		--print) MODE=print; shift;;
		--tmux) MODE=tmux; shift;;
		-h|--help) sed -n '2,20p' "$0"; exit 0;;
		--) shift; break;;
		-*) echo "unknown option: $1" >&2; exit 1;;
		*) break;;
	esac
done
FILTERS=("$@")

fail() { echo "error: $*" >&2; exit 1; }

# 1. GitHub access (dispatch reads GITHUB_TOKEN, else `gh auth token`)
command -v gh >/dev/null || fail "gh (GitHub CLI) is not installed; see docs/how-to-generate-certs.md"
if [ -z "${GITHUB_TOKEN:-}" ] && ! gh auth status >/dev/null 2>&1; then
	fail "not authenticated with GitHub: run 'gh auth login -h github.com -w -p https' or set GITHUB_TOKEN"
fi

# 2. Images the run would queue: release assets with a dispatch content type
#    (application/vnd.dispatch+*) whose name contains any filter, as dispatch selects them.
#    dispatch queues them sorted by name.
errf=$(mktemp)
trap 'rm -f "$errf"' EXIT
assets=$(gh api "repos/$OWNER/$REPO/releases/tags/$TAG" \
	--jq '.assets[] | select(.content_type | startswith("application/vnd.dispatch+")) | .name' 2>"$errf") \
	|| fail "cannot read release '$TAG' of $OWNER/$REPO ($(cat "$errf"))"
assets=$(LC_ALL=C sort <<< "$assets")
[ -n "$assets" ] || fail "release '$TAG' of $OWNER/$REPO has no dispatch-enabled images"
selected=()
while read -r name; do
	if [ ${#FILTERS[@]} -eq 0 ]; then
		selected+=("$name")
		continue
	fi
	for f in "${FILTERS[@]}"; do
		if [[ "$name" == *"$f"* ]]; then
			selected+=("$name")
			break
		fi
	done
done <<< "$assets"

echo "Release:  $OWNER/$REPO@$TAG"
echo "Filters:  ${FILTERS[*]:-(none: all images)}"
if [ ${#selected[@]} -eq 0 ]; then
	echo "Available images:" >&2
	sed 's/^/  /' <<< "$assets" >&2
	fail "no image matches the filters"
fi
echo "Queue (${#selected[@]} image(s), booted in this order):"
printf '  %s\n' "${selected[@]}"
[ "$MODE" = list ] && exit 0

# 3. Results are filed as issues in the same repository
has_issues=$(gh api "repos/$OWNER/$REPO" --jq .has_issues 2>/dev/null || true)
[ "$has_issues" = false ] && fail "issues are disabled in $OWNER/$REPO; enable them so dispatch can post results"

# 4. Dispatch Host
[ -x "$BIN" ] || fail "dispatch is not installed; run .claude/skills/setup-dispatch/scripts/setup-dispatch.sh"
installed=$(cat "$ROOT/.dispatch/TAG" 2>/dev/null || echo unknown)
pinned=$(sed -n 's/^DISPATCH_TAG=//p' "$ROOT/versions.env" 2>/dev/null || true)
echo "dispatch: $installed  [$BIN]"
if [ -n "$pinned" ] && [ "$installed" != "$pinned" ]; then
	echo "  note: versions.env pins DISPATCH_TAG=$pinned, the release validated with the images"
fi
if ! systemctl is-active --quiet avahi-daemon 2>/dev/null && ! pgrep -x avahi-daemon >/dev/null 2>&1; then
	fail "avahi-daemon is not running; dispatch registers itself over mDNS: sudo systemctl enable --now avahi-daemon"
fi
port="${BIND:-0.0.0.0:8080}"
port="${port##*:}"
if command -v ss >/dev/null && [ -n "$(ss -Hltn "sport = :$port" 2>/dev/null)" ]; then
	fail "port $port is already in use (another dispatch?); stop it or pass --bind ADDR:PORT"
fi

# 5. HTTP boot URL(s) to configure on the Test Server
bind_addr="${BIND:-0.0.0.0:8080}"
bind_addr="${bind_addr%:*}"
if [ "$bind_addr" = 0.0.0.0 ] || [ -z "$bind_addr" ]; then
	# The default route's interface first; skip container/VM bridges
	default_if=$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
	addrs=$(ip -4 -o addr show scope global 2>/dev/null \
		| awk -v d="$default_if" '$2 !~ /^(docker|br-|veth|virbr|cni|flannel|cali|kube|vxlan)/ {
			sub(/\/.*/, "", $4); print ($2 == d ? 0 : 1), $4 }' \
		| sort -s -k1,1 | cut -d' ' -f2)
else
	addrs=$bind_addr
fi
echo "HTTP boot URL for the Test Server (append '?foo.efi' if its boot menu needs an .efi extension):"
for a in ${addrs:-"<dispatch-host-ip>"}; do
	echo "  http://$a:$port${HTTP_PATH:-/dispatch}"
done

cmd=("$BIN" --owner "$OWNER" --repo "$REPO" --tag "$TAG")
[ -n "$BIND" ] && cmd+=(--bind "$BIND")
[ -n "$HTTP_PATH" ] && cmd+=(--path "$HTTP_PATH")
cmd+=("${FILTERS[@]}")
cmdline=$(printf '%q ' "${cmd[@]}")
echo

case "$MODE" in
	print)
		echo "$cmdline"
		;;
	tmux)
		command -v tmux >/dev/null || fail "tmux is not installed"
		# A dedicated tmux server inherits this environment (GITHUB_TOKEN, proxies)
		# without passing secrets on a command line.
		tmux -L "$SESSION" has-session -t "$SESSION" 2>/dev/null \
			&& fail "tmux session '$SESSION' already exists; attach with 'tmux -L $SESSION attach -t $SESSION' or stop it with 'tmux -L $SESSION kill-session -t $SESSION'"
		# Keep the pane open after dispatch exits so startup errors stay readable
		tmux -L "$SESSION" new-session -d -s "$SESSION" -x 160 -y 50 bash -c \
			'"$@"; rc=$?; echo; echo "dispatch exited (status $rc); press Enter to close"; read -r _' \
			_ "${cmd[@]}"
		sleep 3
		echo "dispatch is running in tmux session '$SESSION':"
		echo "  attach (q quits dispatch, Ctrl-b d detaches): tmux -L $SESSION attach -t $SESSION"
		echo "  status snapshot:                              tmux -L $SESSION capture-pane -p -t $SESSION"
		echo "  stop:                                         tmux -L $SESSION kill-session -t $SESSION"
		echo
		tmux -L "$SESSION" capture-pane -p -t "$SESSION"
		;;
	run)
		[ -t 0 ] && [ -t 1 ] || fail "dispatch is an interactive TUI and needs a terminal; use --tmux or --print"
		exec "${cmd[@]}"
		;;
esac
