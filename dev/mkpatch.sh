#!/usr/bin/env bash
# Regenerate the kernel patch from the checkout in linux/ (branch `pnfs`).
#
#   dev/mkpatch.sh            # write nix/patches/pnfs-layout-6.18.patch
#   dev/mkpatch.sh --check    # exit 1 if the patch on disk is out of date
#
# The patch is `git diff baseline` over the WHOLE tree: every tracked file that
# differs from the tag the checkout is based on, and nothing else. `baseline` is
# the stable release the series sits on (v6.18.66), so the tree's history is the
# source of truth and build artifacts cannot leak in - they are untracked.
#
# There is deliberately no list of files to include. There used to be one, "so
# that the patch's coverage is a decision and not an accident", and it was left
# wrong three times: a hook in fs/nfs/read.c, one in fs/nfs/pnfs.c and one in
# fs/nfsd/export.c each compiled, linked and passed every check that did not
# exercise them, because the generated patch did not contain them (doc/gotchas.md
# 40 and 50). A list that has to be kept in step by hand is a bug waiting for
# the next file; a diff of the tree has nothing to keep in step.
#
# What can still go wrong is a NEW file that is not tracked, which `git diff`
# does not show. That is refused below, rather than left to be noticed.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
spike=${SPIKE:-$root/linux}
out=${OUT:-$root/nix/patches/pnfs-layout-6.18.patch}
baseline=${BASELINE:-baseline}

if ! git -C "$spike" rev-parse --verify --quiet "$baseline^{commit}" >/dev/null; then
	echo "mkpatch: $spike has no '$baseline' to diff against" >&2
	echo "mkpatch:   git -C $spike tag baseline <the release this series is based on>" >&2
	exit 1
fi

# A file the patch would miss: new, untracked, and not ignored. Build output is
# ignored; a source file that is neither tracked nor ignored is somebody's
# forgotten `git add`.
untracked=$(git -C "$spike" ls-files --others --exclude-standard)
if [ -n "$untracked" ]; then
	echo "mkpatch: untracked files are not in the patch - git add them, or ignore them:" >&2
	echo "$untracked" | sed 's/^/mkpatch:   /' >&2
	exit 1
fi

# --check: generate as usual, but compare against the patch on disk instead of
# replacing it, so a caller can tell whether the test would build the checkout's
# current state. Same generation path, so it cannot disagree with a real run.
check_against=
if [ "${1:-}" = "--check" ]; then
	check_against=$out
	out=$(mktemp)
fi

git -C "$spike" diff --no-abbrev "$baseline" > "$out"
nfiles=$(grep -c '^diff --git' "$out" || true)

if [ -n "$check_against" ]; then
	if [ -f "$check_against" ] && cmp -s "$out" "$check_against"; then
		rm -f "$out"
		exit 0
	fi
	echo "mkpatch: $check_against does not match the checkout" >&2
	rm -f "$out"
	exit 1
fi

echo "wrote $out ($(wc -l < "$out") lines, $nfiles files)"
