# TODO

What is left, and how ready this actually is. The design is in
[`doc/design.md`](doc/design.md).

## Working, and tested

The data path both ways on btrfs and bcachefs, with a fallback at every layer;
authorization through nfsd's own `fh_verify`/`nfsd_open`, with the refusals
tested on the wire; NFS's stability levels and the serving write verifier on the
wire, with commits through the MDS; codec providers findable by module alias and
rate limited; the codec table owned by the filesystem rather than by the layout
type; durability across a server crash; two clients staying coherent; and the
backend's two promote paths - a read filling the cache, and `promote_on_write`
filling it from the write.

## Fixed: the truncated/partial-write reports

The actual cause of the truncation reports that motivated the last several
rounds of descriptor/live-range work was not in any of that work. Two
independent bugs, both now fixed (see `doc/gotchas.md` 32-38 for the full
account):

- **The size clobber (gotcha 32).** An encoded write's completion copied the
  btree's `bi_size` onto the VFS inode unconditionally
  (`bch2_inode_update_after_write(..., ATTR_SIZE|...)`), rather than only
  ever growing it. The VFS `i_size` legitimately runs ahead of the btree
  whenever there is dirty, unsynced data, so a data-service write
  completing after an MDS write to a later range pulled the file's visible
  size back down - and this filesystem's writeback silently drops
  whatever is past `i_size` on every call. This is almost certainly the
  dominant cause of "file came back truncated to a page/unit boundary,
  with no error reported anywhere."
- **The padding-from-a-not-uptodate-page hazard (gotcha 33; gone - the padding no longer
  exists, gotcha 52).** A sub-sector
  write pads its unit from the request's own cached pages, on the
  assumption that those pages hold the file's bytes. They do, in general,
  only while the folio is uptodate - which an `O_WRONLY` writer's fresh
  page is not, unless something read it in first. This is a corruption
  bug (wrong bytes at the edges of a sub-sector write), not strictly a
  truncation, but it is reachable by the same append/overwrite shapes and
  worth ruling out or in separately.

Also fixed along the way, lower severity: a response descriptor built from
the wrong one of two `bch2_bkey_pick_read_device()` picks on a multi-replica
extent (gotcha 35); a read reporting manufactured zeros as a confident,
complete success when its walk stopped at a possibly-stale cached `i_size`
rather than a real EOF, instead of an honest short read NFS already knows how
to retry correctly (gotcha 34); the move path (rebalance/copygc) losing its
ability to reclaim a trimmed encoded extent's dead space, because a gate
meant only for the data-service write path was loosened for every encoded
writer (gotcha 38); a leaked `struct file` on every successful data-service
PROBE (gotcha 36); and the data service resolving its own address in the
wrong network namespace (gotcha 37).

**What this does not mean**: these fixes are reviewed against the code paths
they touch, and `nix/sizeclobber.c`'s two modes are deterministic,
race-free reproductions of 32 and 33 added to `nix/tests/bcachefs.nix` - but
the full NixOS VM suite has not been re-run end to end since. Before trusting
this on anything that matters, run it (`dev/run-nixos-test.sh` /
`nix flake check`) and confirm `sizeclobber clobber`/`sizeclobber padding`
pass and the existing suite still does too. (`sizeclobber padding` is now the check that the
tail of a file written by a writer that never read it is built from the request's own bytes and
zeros - the client's half of the write rule - and asserts the write went through the data service.)

## Fixed: most of the read-side waste for a sequential reader

See `doc/gotchas.md` 39 for the full account. `bc_readahead_expand()` and
`bc_expand_read_folio()` (moved: it took `invalidate_lock` recursively, gotcha 53; the fault-path
expansion is `bc_expand_fault()`, called from `nfs_vm_fault()`) widen a readahead window or a single-folio read to
an actual unit boundary (not just a unit-sized count, which `pg_units`
already gave it) - which is what a sequential reader's `ds_read_wasted`
figure (#27/#28, ~68% on the deployment-shaped bed) mostly turns out to be:
every unit re-fetched once by the request that straddled it and once more
by the neighbour that finished the job, for bytes the application reads
exactly once either way.

Measured on `nix/seqread.c`'s two arms (a small-file loop and one large
mmap'd file, both read sequentially through a second mount): waste fell to
under 4% (mmap) and under 0.02% (small files), full suite green on both the
`lan` and `gce-network-storage` profiles (`bcachefs`, `bcachefs-gce-network-storage`,
`btrfs`, `btrfs-gce-network-storage`, `promote`, `promote-on-write`, both
module checks, `emulation` - `bcachefs-kmsan` not run). Unlike the previous
entry, this one *was* taken all the way through the full suite before being
called done - see gotcha #40 for why that discipline mattered more than
usual this time.

**What is not covered**: this is the read side only; the same count-vs-offset
cut exists in the write path's `pg_test` too (still `pnfs_generic_pg_test`,
unmodified) and was deliberately left alone to keep the read measurement
uncontaminated - see the commit. `MADV_SEQUENTIAL` on the mmap side is not
required for correctness (the folio hook that covered the un-hinted
case) but is still the cheaper, more predictable path where the application
can use it. And `pnfs_waste.sh` against a real workload, not `seqread.c`
against a synthetic one, is still the way to know what a given deployment
actually gets.

## What is next

### Before and after the release

The prioritised list is in [`doc/release-review.md`](doc/release-review.md) (what to do
before a release, what to simplify after, and the Rust question). What it leaves open:

- **Lift the block-size < page-size mitigation?** The wrong tail at 512-byte blocks (gotcha 49)
  was the client's page-unaligned unit buffer and is fixed; with the mitigation bypassed the
  adversarial pass measured 0 of 228 files wrong against 54 of 228 with the old slab allocation
  (19 shapes x 12 repeats x 2 modes). **Decision: the mitigation stays** (no layout for blocks
  smaller than a page); what lifting it needs is a test run: remove the `if` in
  `bch2_encoded_extent_unit_max()`, turn `encoded-limits`' "no layout at 512" arm into "full
  service at 512", and run both suites on a 512-byte format. A forged WRITE to such a filesystem is
  refused too since the data service refuses any filesystem with `unit_max() == 0` (gotcha 55).
- **The bcachefs half is pinned to v1.39.7 and moving past it is a Rust port.** Upstream's
  `master` has no C left in `fs/` and no C-only build; every upstream file the fork edits is
  gone. Switch criteria and the cost are in `doc/release-review.md` section 4.
- **Files written by an earlier build of the fork can hold sector-granular keys.** Since gotcha
  52 the data service makes whole-block keys only, and the compensations for the old kind are
  deleted (writeback's partial-block hook, the mover's `unaligned` clauses, reconcile's
  exemption). A filesystem that already has such a key would hit upstream's `BUG_ON`s in a mover.
  There is no deployment yet; if one appears, copy those files (rewrite them through ordinary
  I/O) before the first mover runs. Worth a one-off `fsck` pass that flags them if it comes to it.
- **The userspace tools.** Reconcile's predicate is shared between the module and the tools; the
  fork no longer changes it (gotcha 52), so the stock tools agree with the module again. The flake
  still builds the tools from the patched tree.
- **Done: the btrfs control backend's read descriptor** (gotcha 54): it described the whole stored
  frame as live, so a client decoded old bytes after a mid-file overwrite, a truncate or an append.
  Fixed, and `nix/tests/btrfs.nix` now has the shapes (tails, mid-extent overwrites by each writer,
  truncates, appends) against three readers.
- **Parked work was deleted, not lost.** The sibling branches (`pool-hot-path`,
  `promote-on-write`, `nix-emulation-bed`, `promote-durability0`, `fix-rate-shaping`), the
  `.worktrees/` checkouts and the older `backup/*` refs were archived as git bundles in
  `~/.cache/pnfs-archive-2026-12-09/` (`top`, `linux`, `bcachefs-tools`; `git bundle verify`
  passes) and removed. They were on the 6.18.50 / v1.39.6 bases; restoring one is a rebase.

### Decisions and open items from the second adversarial pass (2026-12-10)

Done, each with a test that fails without it and passes with it (numbers in the commits and
`doc/gotchas.md` 53-55): the client's recursive `invalidate_lock` (`encoded-lockdep`, a new check
on a lock-validator kernel; the `->read_folio` expansion hook is gone, and its job - a random mmap
fault gets the whole unit - is done from `nfs_vm_fault()` before the lock is taken; `bcachefs` asserts it); the btrfs read
descriptor (`btrfs`); the i_rwsem choice in the data service's write (`encoded-move` races two
tail writes into one block and fails both with no lock and with the shared lock always); a forged
WRITE to a filesystem the service does not serve, which could BUG the server when the file was
next read (`encoded-limits`); stale test code and comments for removed things; the client's
unchecked sums of the peer's descriptor (hardening, no test: a hostile service is outside the
threat model).

Decided by the owner, documented, not changed:

- **The data service serves a stored frame whole**, so a peer that can read a file can decode the
  old bytes outside the live range after an overwrite or a truncate (`doc/security.md`; asserted
  by `encoded-move` so the document cannot drift).
- **The service keeps serving a key that is only partly live** (a trimmed key's frame is sent whole).
- **The zero-fill past a request's end is the peer's word** (`doc/security.md`; asserted).
- **The block-size < page-size mitigation stays.**

Open, needs a decision:

- **Files written by an earlier build of the fork can hold sector-granular keys** (above): the owner is
  deciding; nothing was added for it.

- **`ei_last_dirtied` is never initialised on a new inode** (upstream, found by KMSAN, gotcha 56).
  `__bch2_new_inode` leaves it as slab garbage until a page is dirtied through a path that
  sets it; `bch2_writepages` uses it as the write-point hash, so after an NFS truncate the
  first writeback picks an arbitrary write point. Benign (only a hash slot) and one line to
  fix, but in an upstream file, so left alone: it is the source of the allocator reports KMSAN
  still lists.

### More tests

Still not covered: reconnect and retry mid-request (the failure-mode test drops
the port, which reconnects by itself; the transport-rebuild regression is a
gated arm), memory pressure, architectures other than x86_64, and a same-file
read A/B. Longer term these belong in a tracked home (ktest/xfstests) rather
than a NixOS test.

Two concurrent writers to one file are deliberately not tested: per-unit
latest-write-wins is what the MDS path gives too, and "one of these contents,
per unit" is not a useful assertion.

### A separate data-service node

The data service's COMMIT procedure and its commit hooks are what makes it a
*separate* node rather than the MDS. Today MDS == DS, so `proc_layoutcommit` is
a no-op and the per-inode limits cannot go stale; splitting them turns both of
those shortcuts into work.

### Upstreaming

The kernel series is the form to send. Two pieces are contentious: the new
`fs/encoded_extent.c` core file and its registry (decide where it really
belongs), and the durability wire change, which changes the data service
protocol version and adds a stability contract the core vtable carries. The RPC
program number needs an IANA assignment or a vendor range, and the layout type
number is experimental.

## Readiness, honestly

It is a working, well-tested **prototype, not production-ready**, for either
backend.

| | btrfs | bcachefs |
|---|---|---|
| works end to end | yes | yes |
| test depth | reads, writes, fallback, codec A/B, durability, crash, coherence (two clients), failure modes (unreachable service, ENOSPC, the payload ceiling), throughput, concurrency | the same, plus the backend promote checks (read-time, and write-time with `promote_on_write`) |
| coherence | two clients, incl. a held delegation and an NFSv3 reader | same |
| durability | stable/unstable both ways; commits through the MDS and the backend's own fsync | same |
| authorization | nfsd's own `fh_verify`/`nfsd_open` per request; refusals tested | same |
| code location | kernel tree patch | kernel patch **+ out-of-tree module** |

What production would require, in order: a decision on the trust/deployment
model (it is a trusted-LAN service: the data service port has no transport
security of its own and belongs behind the nfsd network boundary, and the GSS
path refuses rather than downgrading); the data service's COMMIT procedure and
commit hooks; the failure modes above; a perf pass on both backends; and an
upstream-or-vendor-patchset decision.
