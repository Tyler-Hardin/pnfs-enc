# Migrating a filesystem written by an earlier build

**Who needs this:** a bcachefs filesystem that was written *through the data service* by a
build of this fork from before block-granular keys (gotcha 52). Those builds ended an
extent key where the request's data ended, to the 512-byte sector. Upstream bcachefs
assumes keys are whole blocks, and the current build no longer carries the workarounds
that kept the old kind harmless. A filesystem written only by ordinary I/O, or only by the
current build, has none.

**What goes wrong if you skip it:** reads, O_DIRECT, serving through the data service and
ordinary overwrites of such a file are fine. A mover that has to decode one of these keys -
reconcile recompressing, `device evacuate`, copygc, a rebalance - hits an upstream
assertion in the write path (a kernel `BUG` in `bch-reconcile`), and a truncate or
hole-punch into the key's last block fails with EIO and a `misaligned write` warning
(found by QA; `doc/gotchas.md` 52). So migrate **before** running the current build on it.

## 1. Find out (read-only, any time)

```
sudo dev/find-sector-keys.sh /srv/export          # filesystem mounted; debugfs mounted
sudo dev/find-sector-keys.sh /srv/export --keys   # also each offending key
```

It reads the kernel's debugfs dump of the extents btree and the directory tree, and writes
nothing. It lists each affected file with its size, and says how many bytes that is. Exit 0
means none: you are done. Exit 2 means it could not run (it says why) - it never reports
"none" unless it recognised keys to examine.

## 2. Migrate (a maintenance window)

The migration replaces each affected file with a verified copy of itself, which changes its
inode number and the NFS file handle clients hold. **Stop the export first** (no client may
be using the filesystem): `systemctl stop nfs-server`, or `exportfs -ua` and wait for
`/proc/fs/nfsd/clients` to empty. The script refuses to `--go` while nfsd has clients.

```
sudo dev/migrate-sector-keys.sh /srv/export                 # dry run: the plan, nothing changed
sudo dev/migrate-sector-keys.sh /srv/export --go --limit 5  # the five smallest files first
sudo dev/migrate-sector-keys.sh /srv/export --go            # the rest
```

For each file it copies it (`cp -a --reflink=never`: mode, owner, timestamps, xattrs, ACLs) to
a hidden `.migrate.*` file in the same directory, checks the source did not change meanwhile,
fsyncs, compares **byte for byte** plus size/mode/owner/mtime/xattrs, then renames over the
original and fsyncs the directory. Nothing is modified in place, so a crash or Ctrl-C leaves
each file either as it was or as its verified copy; the next run deletes a stray temporary and
continues. It needs free space for one copy of the largest affected file.

It skips, and says so, a file with more than one hard link (copying would break the link:
remove the extra links, run, and re-create them), anything immutable or append-only, a file
that changed while it was being copied, and any inode it cannot match to a path. The exit
status is 0 only when nothing is left.

## 3. Check and deploy

```
sudo dev/find-sector-keys.sh /srv/export     # must say: no key that is not a whole number of blocks
```

Optionally unmount and `bcachefs fsck -n <devices>` for the offline view. Then deploy the
current build and re-export.

## What it cannot fix

**Keys held only by a snapshot or an older subvolume** survive the rewrite of the live file,
and so do reflinked extents (a reflink key is not any one file's). The script reports them
(`NOTE: more than one snapshot id`, `reflink`) and exits nonzero. Delete the snapshot, or
copy the data out of it, before running a mover.

## What was tested

`nix/tests/legacy-migration.nix` (not a flake check; its header says how to re-run it) built a
filesystem with the old data service: files with a tail, with ownership/mode/xattr/mtime, a
sparse file, a hard-linked pair and a whole-block control file. A dry run changed nothing;
`--go` refused with an nfsd client; `--limit 1` rewrote one file; the full run skipped the
pair and rewrote the rest with contents, metadata and xattrs identical and the sparse file
still sparse; after the second link was removed the last run finished clean; a second run was
a no-op; the client read every file correctly; an offline fsck was clean.
