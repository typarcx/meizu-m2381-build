#!/usr/bin/env bash
# Check out the kernel source pinned by kernel.lock.
# Usage: ./setup.sh [target-dir]   (defaults to $KERNEL_SRC or ../meizu20-linux)
set -euo pipefail

BASE_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
LOCK="$BASE_DIR/kernel.lock"
DEFAULT_KERNEL_SRC="$(dirname -- "$BASE_DIR")/meizu20-linux"
TARGET=${1:-${KERNEL_SRC:-$DEFAULT_KERNEL_SRC}}

die() {
	printf 'ERROR: %s\n' "$*" >&2
	exit 1
}

read_lock() {
	local key=$1 k v
	[[ -s "$LOCK" ]] || die "required file missing or empty: $LOCK"
	while IFS='=' read -r k v || [[ -n "$k" ]]; do
		[[ "$k" == "$key" && -n "$v" ]] && { printf '%s' "$v"; return 0; }
	done < "$LOCK"
	die "kernel.lock missing $key"
}

REPO=$(read_lock KERNEL_REPO)
COMMIT=$(read_lock KERNEL_COMMIT)

if [[ -e "$TARGET/.git" ]]; then
	HEAD=$(git -C "$TARGET" rev-parse HEAD 2>/dev/null) \
		|| die "cannot read git HEAD in $TARGET"
	[[ "$HEAD" == "$COMMIT" ]] \
		|| die "$TARGET is at $HEAD but kernel.lock pins $COMMIT; refusing to overwrite an existing tree (update kernel.lock or move the tree aside)"
	printf 'OK: %s already at pinned commit %s\n' "$TARGET" "$COMMIT"
	exit 0
fi
[[ ! -e "$TARGET" ]] || die "$TARGET exists but is not a git checkout"

printf '==> cloning %s into %s\n' "$REPO" "$TARGET"
git clone "$REPO" "$TARGET"
git -C "$TARGET" checkout --detach "$COMMIT"
printf 'OK: kernel source pinned at %s\n' "$COMMIT"
