#!/usr/bin/env bash
# Rewrite the files on a mounted bcachefs that hold an extent key which is not a
# whole number of blocks, so that every key is. See dev/find-sector-keys.sh for what
# those keys are, where they came from, and why they matter.
#
#   dev/migrate-sector-keys.sh /srv/export              # DRY RUN: what it would do
#   dev/migrate-sector-keys.sh /srv/export --go         # do it
#   dev/migrate-sector-keys.sh /srv/export --go --limit 5   # only the 5 smallest files
#
# For each affected regular file, and nothing else:
#
#   1. copy it, with ordinary reads and writes, to a hidden temporary file in the
#      SAME directory (cp -a: mode, owner, timestamps, xattrs and ACLs come with it;
#      --reflink=never so the copy owns its own data);
#   2. check that the source did not change while it was being copied;
#   3. fsync the copy and compare it with the source BYTE FOR BYTE, and compare size,
#      mode, owner and mtime;
#   4. rename it over the original (atomic) and fsync the directory.
#
# Nothing is ever modified in place, so there is no moment at which a file is half
# migrated: a crash or a Ctrl-C leaves each file either as it was or as its verified
# copy, plus at most one stray `.migrate.*` file, which the next run deletes first.
# Re-running is safe and picks up where it stopped. No kernel code is involved: the
# old keys are only READ (which has always worked) and are deleted with the old file.
#
# What changes about a file: its inode number and creation time, and the file handle
# NFS clients hold for it. So STOP the NFS export (or at least have no client using
# it) first; the script refuses to run while nfsd has clients unless --force-nfs.
#
# What it will not do, and says so: skip a file with more than one hard link (copying
# would break the link), a file that is not a regular file, one with chattr +i or +a, one that changed
# while being copied, and anything it cannot match to a path. Keys that live only in a
# snapshot or an older subvolume survive rewriting the live file; the final check
# lists them and the exit status says the migration is not complete.
#
# Needs free space for one copy of the largest affected file, plus a margin.
# Exit status: 0 = nothing left that is not whole blocks; 1 = work remains or some
# file was skipped; 2 = could not run.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mnt=${1:-}
go=0; force_nfs=0; limit=0
shift || true
while [ $# -gt 0 ]; do
	case "$1" in
	--go) go=1 ;;
	--force-nfs) force_nfs=1 ;;
	--limit) shift; limit=${1:?--limit needs a number} ;;
	*) echo "migrate-sector-keys: unknown option $1" >&2; exit 2 ;;
	esac
	shift
done
if [ -z "$mnt" ] || [ "$mnt" = "-h" ] || [ "$mnt" = "--help" ]; then
	sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
	exit 2
fi
[ -d "$mnt" ] || { echo "migrate-sector-keys: $mnt is not a directory" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "migrate-sector-keys: needs root" >&2; exit 2; }
# The detector sits beside this script; FIND_SECTOR_KEYS names it when it does not.
find_keys=${FIND_SECTOR_KEYS:-$here/find-sector-keys.sh}
[ -f "$find_keys" ] || { echo "migrate-sector-keys: cannot find $find_keys" >&2; exit 2; }
[ -x "$find_keys" ] || find_keys="bash $find_keys"

# NFS clients hold file handles that this changes.
if [ "$go" = 1 ] && [ "$force_nfs" = 0 ] && [ -d /proc/fs/nfsd/clients ]; then
	n=$(ls /proc/fs/nfsd/clients 2>/dev/null | wc -l)
	if [ "$n" != 0 ]; then
		echo "migrate-sector-keys: nfsd has $n client(s). Stop the export first (systemctl stop nfs-server," >&2
		echo "  or exportfs -ua and wait for the clients to go), or pass --force-nfs if you know none is" >&2
		echo "  using $mnt." >&2
		exit 2
	fi
fi

# Strays from an interrupted run: only ours, only here.
find "$mnt" -xdev -type f -name '.migrate.*' -print0 2>/dev/null | while IFS= read -r -d '' f; do
	echo "removing a stray temporary from an interrupted run: $f" >&2
	[ "$go" = 1 ] && rm -f -- "$f"
done || true

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "== detecting" >&2
set +e
$find_keys "$mnt" --inodes > "$tmp/inodes" 2> "$tmp/detect.err"
rc=$?
set -e
cat "$tmp/detect.err" >&2
case $rc in
0) echo "nothing to do: every key is a whole number of blocks" >&2; exit 0 ;;
1) ;;
*) echo "migrate-sector-keys: the detector could not run (rc=$rc)" >&2; exit 2 ;;
esac

# inode -> path, by find(1) with NUL separators so no file name can confuse it.
declare -A want
while read -r i; do want[$i]=1; done < "$tmp/inodes"

: > "$tmp/plan"          # size \0 path \0  (sorted later)
skipped=0
declare -A seen
while IFS= read -r -d '' ino && IFS= read -r -d '' links && IFS= read -r -d '' size && IFS= read -r -d '' path; do
	[ -n "${want[$ino]:-}" ] || continue
	seen[$ino]=1
	if [ "$links" != 1 ]; then
		echo "SKIP (hard link count $links): $path" >&2
		skipped=$((skipped + 1)); continue
	fi
	attrs=$(lsattr -d -- "$path" 2>/dev/null | cut -c1-20 || true)
	case "$attrs" in *i*|*a*) echo "SKIP (immutable/append-only): $path" >&2; skipped=$((skipped + 1)); continue ;; esac
	printf '%s\0%s\0' "$size" "$path" >> "$tmp/plan"
done < <(find "$mnt" -xdev -type f -printf '%i\0%n\0%s\0%p\0' 2>/dev/null)

for i in "${!want[@]}"; do
	[ -n "${seen[$i]:-}" ] || { echo "SKIP (inode $i is not a regular file under $mnt: deleted, other subvolume, or a snapshot)" >&2; skipped=$((skipped + 1)); }
done

# Smallest first: the cheap ones prove the procedure before the expensive ones.
mapfile -d '' -t plan < <(
	while IFS= read -r -d '' s && IFS= read -r -d '' p; do printf '%s\t%s\0' "$s" "$p"; done < "$tmp/plan" |
	sort -z -t$'\t' -k1,1n
)
total=${#plan[@]}
bytes=0; biggest=0
for e in "${plan[@]}"; do s=${e%%$'\t'*}; bytes=$((bytes + s)); [ "$s" -gt "$biggest" ] && biggest=$s; done
echo "== plan: $total file(s), $bytes bytes to copy, largest $biggest bytes; $skipped skipped" >&2

avail=$(df -B1 --output=avail "$mnt" | tail -1 | tr -d ' ')
if [ "$avail" -lt $((biggest + biggest / 10 + 1048576)) ]; then
	echo "migrate-sector-keys: not enough free space ($avail bytes) for a copy of the largest file ($biggest)" >&2
	exit 2
fi

if [ "$go" = 0 ]; then
	n=0
	for e in "${plan[@]}"; do
		n=$((n + 1)); [ "$limit" -gt 0 ] && [ "$n" -gt "$limit" ] && break
		printf 'would rewrite %12s  %s\n' "${e%%$'\t'*}" "${e#*$'\t'}"
	done
	echo "== dry run: nothing was changed. Run again with --go to do it." >&2
	exit 1
fi

fail=0; done_n=0
stat_sig() { stat -c '%s %f %u %g %Y' -- "$1"; }    # size mode uid gid mtime(s)
for e in "${plan[@]}"; do
	[ "$limit" -gt 0 ] && [ "$done_n" -ge "$limit" ] && break
	path=${e#*$'\t'}
	dir=$(dirname -- "$path")
	new=$(mktemp -u -p "$dir" .migrate.XXXXXXXX)

	before=$(stat -c '%s %Y %Z' -- "$path")
	if ! cp -a --reflink=never -- "$path" "$new"; then
		echo "FAIL (copy): $path" >&2; rm -f -- "$new"; fail=1; continue
	fi
	sync -- "$new"
	if [ "$before" != "$(stat -c '%s %Y %Z' -- "$path")" ]; then
		echo "SKIP (changed while being copied): $path" >&2; rm -f -- "$new"; skipped=$((skipped + 1)); continue
	fi
	if ! cmp -s -- "$path" "$new"; then
		echo "FAIL (copy differs from the original - left alone): $path" >&2; rm -f -- "$new"; fail=1; continue
	fi
	if [ "$(stat_sig "$path")" != "$(stat_sig "$new")" ]; then
		echo "FAIL (size/mode/owner/mtime differ - left alone): $path" >&2; rm -f -- "$new"; fail=1; continue
	fi
	if command -v getfattr >/dev/null 2>&1; then
		a=$(getfattr -h -d -m - --absolute-names -- "$path" 2>/dev/null | grep -v '^# file' || true)
		b=$(getfattr -h -d -m - --absolute-names -- "$new" 2>/dev/null | grep -v '^# file' || true)
		[ "$a" = "$b" ] || { echo "FAIL (extended attributes differ - left alone): $path" >&2; rm -f -- "$new"; fail=1; continue; }
	fi
	mv -T -- "$new" "$path"
	sync -- "$dir"
	done_n=$((done_n + 1))
	echo "rewrote $done_n/$total: $path"
done

echo "== checking" >&2
set +e
$find_keys "$mnt" --inodes > "$tmp/after" 2> "$tmp/after.err"
rc=$?
set -e
cat "$tmp/after.err" >&2
if [ "$rc" = 0 ] && [ "$fail" = 0 ] && [ "$skipped" = 0 ]; then
	echo "== done: $done_n file(s) rewritten, every key is a whole number of blocks" >&2
	exit 0
fi
echo "== NOT COMPLETE: $done_n rewritten, $skipped skipped, failures=$fail; $(wc -l < "$tmp/after") inode(s) still hold such keys" >&2
exit 1
