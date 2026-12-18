#!/usr/bin/env bash
# Remove what local mkosi builds of sev-certify leave behind and, optionally,
# the project-local mkosi installed by setup-mkosi.sh. Without --yes this is a
# dry run that only lists what would be removed.
#
# Usage: clean-mkosi.sh [scope...] [--image NAME]... [--yes] [--force] [repo-root]
#   --outputs     built images: images/<img>/<img>{,.efi,.initrd,.vmlinuz,...}
#                 and images/.tags
#   --tools       per-image tools trees: images/<img>/mkosi.tools{,.build.cache,
#                 .manifest} and legacy images/<img>/tools/ (mkosi 25)
#   --workspaces  mkosi-workspace-* dirs left behind by aborted builds
#   --cache       mkosi's package cache (~/.cache/mkosi), shared by every mkosi
#                 project of this user; includes --workspaces
#   --mkosi       the project-local mkosi (.mkosi/, .mkosi-env) and the
#                 /usr/local/bin/mkosi link from setup-mkosi.sh --system
#   --all         all of the above
#   --image NAME  limit --outputs/--tools to this image (repeatable)
#   --yes         delete (default: dry run)
#   --force       also delete .mkosi/ if it has local changes
# Default scope: --outputs --tools --workspaces
# Exit status: 0 = done (or dry run), 1 = error, or something was left behind
set -euo pipefail
shopt -s nullglob

scopes=()
images=()
YES=0
FORCE=0
while [ $# -gt 0 ]; do
	case "$1" in
		--outputs|--tools|--workspaces|--cache|--mkosi) scopes+=("${1#--}"); shift;;
		--all) scopes+=(outputs tools workspaces cache mkosi); shift;;
		--image) images+=("${2:?--image needs a name}"); shift 2;;
		--yes) YES=1; shift;;
		--force) FORCE=1; shift;;
		-h|--help) sed -n '2,21p' "$0"; exit 0;;
		-*) echo "unknown option: $1" >&2; exit 1;;
		*) break;;
	esac
done
ROOT="${1:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
ROOT="$(cd "$ROOT" && pwd)"
IMGDIR="$ROOT/images"
if [ ! -f "$IMGDIR/Makefile" ]; then
	echo "error: $ROOT does not look like the sev-certify repo (no images/Makefile)" >&2
	exit 1
fi

[ ${#scopes[@]} -eq 0 ] && scopes=(outputs tools workspaces)
has() { [[ " ${scopes[*]} " == *" $1 "* ]]; }
if has cache && ! has workspaces; then scopes+=(workspaces); fi

if [ ${#images[@]} -eq 0 ]; then
	for d in "$IMGDIR"/host-*/ "$IMGDIR"/guest-*/; do
		images+=("$(basename "$d")")
	done
	all_images=1
else
	for img in "${images[@]}"; do
		if [[ "$img" == */* ]] || [ ! -d "$IMGDIR/$img" ]; then
			echo "error: no image '$img' (see make -C images list)" >&2
			exit 1
		fi
	done
	all_images=0
fi

# Deleting a tools tree or workspace under a running build breaks it
if pids=$(pgrep -f '(^|[ /])mkosi( |$)'); then
	echo "error: mkosi is running; wait for it to finish or stop it first:" >&2
	ps -o pid=,user=,args= -p "$(echo $pids | tr ' ' ',')" | sed 's/^/    /' >&2
	exit 1
fi

targets=()
add() {
	{ [ -e "$1" ] || [ -L "$1" ]; } || return 0
	# Never delete files git tracks (e.g. a config dir that happens to be named tools/)
	if [[ "$1" == "$ROOT"/* ]] && [ -n "$(git -C "$ROOT" ls-files -- "$1" 2>/dev/null)" ]; then
		echo "warning: skipping ${1#"$ROOT"/}: tracked by git" >&2
		return 0
	fi
	targets+=("$1")
}

for img in "${images[@]}"; do
	if has outputs; then
		add "$IMGDIR/$img/$img"
		for f in "$IMGDIR/$img/$img".*; do add "$f"; done
	fi
	if has tools; then
		for f in mkosi.tools mkosi.tools.build.cache mkosi.tools.manifest tools; do
			add "$IMGDIR/$img/$f"
		done
	fi
done
if has outputs && [ "$all_images" = 1 ]; then
	add "$IMGDIR/.tags"
	add "$IMGDIR/.tags.tmp"
fi

# Same lookup as mkosi: $XDG_CACHE_HOME, $CACHE_DIRECTORY, then ~/.cache.
# Builds run as root (sudo) use /var/cache/mkosi and /var/tmp instead.
cache_home="${XDG_CACHE_HOME:-${CACHE_DIRECTORY:-$HOME/.cache}}"
if has cache; then
	add "$cache_home/mkosi"
	add /var/cache/mkosi
	for d in /var/tmp/mkosi-workspace-*; do add "$d"; done
elif has workspaces; then
	for d in "$cache_home"/mkosi/mkosi-workspace-* /var/tmp/mkosi-workspace-*; do add "$d"; done
fi

if has mkosi; then
	if [ -d "$ROOT/.mkosi/.git" ] && [ -n "$(git -C "$ROOT/.mkosi" status --porcelain)" ] && [ "$FORCE" = 0 ]; then
		echo "warning: skipping .mkosi: it has local changes (see git -C .mkosi status; --force deletes anyway)" >&2
	else
		add "$ROOT/.mkosi"
	fi
	add "$ROOT/.mkosi-env"
	# Only the link setup-mkosi.sh --system created, never a distro mkosi
	if [ -L /usr/local/bin/mkosi ] && [ "$(readlink /usr/local/bin/mkosi)" = "$ROOT/.mkosi/bin/mkosi" ]; then
		add /usr/local/bin/mkosi
	fi
fi

echo "Scope: ${scopes[*]}"
[ "$all_images" = 0 ] && echo "Images: ${images[*]}"
if [ ${#targets[@]} -eq 0 ]; then
	echo "Nothing to clean."
	exit 0
fi

# Files from `sudo make` / root builds are not ours to delete; list them instead
mine=()
foreign=()
for t in "${targets[@]}"; do
	if [ -n "$(find "$t" ! -user "$(id -u)" -print -quit 2>/dev/null)" ]; then
		foreign+=("$t")
	else
		mine+=("$t")
	fi
done

show() {
	for t in "$@"; do
		printf '  %8s  %s\n' "$(du -sh "$t" 2>/dev/null | cut -f1)" "${t#"$ROOT"/}"
	done
	printf '  %8s  total\n' "$(du -sch "$@" 2>/dev/null | tail -n1 | cut -f1)"
}

if [ ${#mine[@]} -gt 0 ]; then
	if [ "$YES" = 1 ]; then
		echo "==> Removing:"
	else
		echo "==> Would remove (dry run, pass --yes to delete):"
	fi
	show "${mine[@]}"
fi
if [ ${#foreign[@]} -gt 0 ]; then
	echo "==> Not owned by $(id -un) (left alone; remove with sudo after checking them):"
	show "${foreign[@]}"
	printf '    sudo rm -rf --'
	printf ' %q' "${foreign[@]}"
	echo
fi

[ "$YES" = 1 ] || exit 0

failed=0
for t in "${mine[@]}"; do
	# Tools trees are read-only (dr-xr-xr-x), so make them writable first
	if [ -d "$t" ] && [ ! -L "$t" ]; then
		chmod -R u+w -- "$t" 2>/dev/null || true
	fi
	if ! rm -rf -- "$t"; then
		echo "error: could not remove ${t#"$ROOT"/}" >&2
		failed=1
	fi
done

echo
echo "==> Done."
if has tools || has cache; then
	echo "The next build downloads the Fedora tools tree and packages again, which takes a while."
fi
if has mkosi && [ ! -e "$ROOT/.mkosi" ]; then
	echo "Shells that sourced .mkosi-env still have $ROOT/.mkosi/bin on PATH; open a new shell"
	echo "(or run 'hash -r'). Reinstall with .claude/skills/setup-mkosi/scripts/setup-mkosi.sh."
fi
[ ${#foreign[@]} -eq 0 ] || failed=1
exit "$failed"
