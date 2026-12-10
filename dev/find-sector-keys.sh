#!/usr/bin/env bash
# List the files on a mounted bcachefs that hold an extent key which is not a
# whole number of blocks - the kind an earlier build of the encoded-extent data
# service made (doc/gotchas.md 42, 43, 52) and the current one never does.
#
#   dev/find-sector-keys.sh /srv/export            # as root, filesystem mounted
#   dev/find-sector-keys.sh /srv/export --keys     # also print every offending key
#   dev/find-sector-keys.sh /srv/export --inodes   # only the inode numbers, one per line,
#                                                  # on stdout (for dev/migrate-sector-keys.sh)
#
# READ-ONLY: it reads the kernel's debugfs dump of the extents btree and walks the
# directory tree with find(1). It writes nothing to the filesystem and takes no
# lock beyond what reading the dump takes. Exit status: 0 = none found, 1 = some,
# 2 = could not run.
#
# Why it matters: upstream bcachefs assumes block-granular keys. A key that ends
# mid-block is read, copied and served without trouble - but a mover that has to
# decode it (reconcile recompressing, evacuating a device, copygc) or a truncate or
# hole-punch into its block hits an assertion in upstream's write path. Rewriting
# the file through ordinary I/O replaces the key with whole-block ones.
#
# What it cannot see: data held only by a snapshot or an older subvolume keeps its
# keys when the live file is rewritten, and is listed under its own snapshot id.
set -euo pipefail

mnt=${1:-}
show_keys=0
inodes_only=0
[ "${2:-}" = "--keys" ] && show_keys=1
[ "${2:-}" = "--inodes" ] && inodes_only=1
if [ -z "$mnt" ] || [ "$mnt" = "-h" ] || [ "$mnt" = "--help" ]; then
	sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
	exit 2
fi
[ -d "$mnt" ] || { echo "find-sector-keys: $mnt is not a directory" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "find-sector-keys: needs root (debugfs)" >&2; exit 2; }

# The filesystem's name in sysfs and debugfs. That is its UUID for some mounts and
# the name of its first device (dm-0, nvme0n1p2) for others, so find it by what is
# certain: the mount's source device is one of the filesystem's member devices.
src=$(findmnt -no SOURCE --target "$mnt" 2>/dev/null || true)
name=
if [ -n "$src" ]; then
	IFS=: read -ra srcdevs <<< "${src#UUID=}"
	for sd in "${srcdevs[@]}"; do
		[ -e "$sd" ] || continue
		want=$(basename "$(readlink -f "$sd")")
		for fsdir in /sys/fs/bcachefs/*/; do
			for blk in "$fsdir"dev-*/block; do
				[ -e "$blk" ] || continue
				if [ "$(basename "$(readlink -f "$blk")")" = "$want" ]; then
					name=$(basename "$fsdir")
					break 3
				fi
			done
		done
	done
fi
# Fallbacks: the UUID findmnt reports, or the only bcachefs there is.
if [ -z "$name" ]; then
	u=$(findmnt -no UUID --target "$mnt" 2>/dev/null || true)
	if [ -n "$u" ] && [ -d "/sys/kernel/debug/bcachefs/$u" ]; then
		name=$u
	else
		cands=$(ls /sys/kernel/debug/bcachefs 2>/dev/null || true)
		if [ "$(echo "$cands" | grep -c .)" = 1 ]; then
			name=$cands
		else
			echo "find-sector-keys: cannot tell which bcachefs is $mnt (source '$src'; debugfs mounted? several filesystems?)" >&2
			echo "  in /sys/kernel/debug/bcachefs: $(echo $cands)" >&2
			exit 2
		fi
	fi
fi
uuid=$name
dump=/sys/kernel/debug/bcachefs/$uuid/btrees
[ -r "$dump/extents/keys" ] || { echo "find-sector-keys: $dump/extents/keys is not readable (mount -t debugfs none /sys/kernel/debug)" >&2; exit 2; }

bs=$(stat -f -c %S "$mnt")
[ "$bs" -ge 512 ] 2>/dev/null || { echo "find-sector-keys: could not read the block size" >&2; exit 2; }
blk=$((bs / 512))	# sectors per block

echo "filesystem $uuid (sysfs name) at $mnt, block size $bs ($blk sectors)" >&2

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# A key line looks like
#   u64s 8 type extent 2147483648:2050:U32_MAX len 2 ver 0  : durability: 1
# inode:offset:snapshot, where offset is the key's END sector; len is its size.
# It is a whole number of blocks iff both its end and its size are multiples.
total=0
for bt in extents reflink; do
	[ -r "$dump/$bt/keys" ] || continue
	# fields: 1 u64s  2 N  3 type  4 <key type>  5 inode:offset:snapshot  6 len  7 N ...
	awk -v blk="$blk" -v bt="$bt" -v seen="$tmp/seen.$bt" '
		$3 == "type" && $4 ~ /^(extent|reflink_v)$/ && $5 ~ /^[0-9]+:[0-9]+:/ {
			n++
			split($5, p, ":"); ino = p[1]; off = p[2]; snap = p[3]; len = -1
			for (i = 6; i < NF; i++) if ($i == "len") { len = $(i + 1); break }
			if (len < 0) next
			if (len % blk != 0 || off % blk != 0)
				printf "%s\t%s\t%s\t%s\t%s\t%s\n", bt, ino, snap, off - len, len, off
		}
		END { print n + 0 > seen }' "$dump/$bt/keys"
	total=$((total + $(cat "$tmp/seen.$bt")))
done > "$tmp/keys"

# "None found" is only worth saying if the dump was understood: a format change
# that made this parse nothing would otherwise read as a clean bill of health.
if [ "$total" = 0 ] && [ -s "$dump/extents/keys" ]; then
	echo "find-sector-keys: the extents dump has content but no key line was recognised;" >&2
	echo "  the debugfs format may have changed - NOT reporting the filesystem clean" >&2
	exit 2
fi
echo "examined $total extent key(s)" >&2

bad=$(wc -l < "$tmp/keys")
if [ "$bad" = 0 ]; then
	echo "no key that is not a whole number of blocks" >&2
	exit 0
fi

if [ "$inodes_only" = 1 ]; then
	# Extents only: a reflink key's number is an indirect extent's, not a file's.
	awk -F'\t' '$1 == "extents" { print $2 }' "$tmp/keys" | sort -u
	nrefl=$(awk -F'\t' '$1 == "reflink"' "$tmp/keys" | wc -l)
	echo "$bad key(s) that are not whole blocks in $(awk -F'\t' '$1 == "extents" { print $2 }' "$tmp/keys" | sort -u | wc -l) inode(s)" >&2
	[ "$nrefl" = 0 ] || echo "NOTE: $nrefl of them are reflink (indirect) extents, which are not any one file's" >&2
	[ "$(cut -f3 "$tmp/keys" | sort -u | wc -l)" -le 1 ] || echo "NOTE: more than one snapshot id among them" >&2
	exit 1
fi

# Inode -> path, in one pass over the tree (inodes in the dump are bare inode
# numbers; a second subvolume's inodes are the same numbers in a different
# snapshot id, so such paths are candidates, not certainties).
find "$mnt" -xdev -type f -printf '%i\t%s\t%p\n' > "$tmp/files" 2>/dev/null || true

snaps=$(cut -f3 "$tmp/keys" | sort -u | wc -l)

awk -F'\t' -v show="$show_keys" '
	FILENAME == ARGV[1] { n[$2]++; first[$2] = ($2 in first) ? first[$2] : $1; next }
	{ path[$1] = $3; size[$1] = $2 }
	END {
		for (i in n)
			printf "%s\t%d\t%s\t%s\n", i, n[i], (i in size) ? size[i] : "-", (i in path) ? path[i] : "(no file found: deleted, other subvolume, or outside this mount)"
	}' "$tmp/keys" "$tmp/files" | sort -t$'\t' -k3,3nr | {
	printf "%-20s %6s %14s  %s\n" INODE KEYS SIZE PATH
	while IFS=$'\t' read -r i k s p; do printf "%-20s %6s %14s  %s\n" "$i" "$k" "$s" "$p"; done
}

files=$(cut -f2 "$tmp/keys" | sort -u | wc -l)
bytes=$(awk -F'\t' 'FILENAME == ARGV[1] { want[$2] = 1; next } ($1 in want) { s += $2 } END { printf "%d", s }' "$tmp/keys" "$tmp/files")
echo >&2
echo "$bad key(s) that are not whole blocks, in $files inode(s) holding about $bytes bytes" >&2
if [ "$snaps" -gt 1 ]; then
	echo "NOTE: $snaps distinct snapshot ids among them - rewriting the live files does not touch keys a snapshot still holds" >&2
fi
if [ "$show_keys" = 1 ]; then
	echo >&2
	echo "btree	inode	snapshot	start_sector	len_sectors	end_sector" >&2
	cat "$tmp/keys" >&2
fi
exit 1
