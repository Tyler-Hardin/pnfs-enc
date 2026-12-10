# Release review: simplification, unification, and the Rust question

A review of the updated/rebased version (nixpkgs 26.11, Linux 6.18.66, bcachefs-tools
v1.39.7) done before cutting a release. Four read-only reviews (kernel patch,
bcachefs-side fork, repo/tests/docs/Nix, upstream Rust status) plus checks of the
claims that matter. **[V]** = checked by the author of this document against the code
or a run; **[R]** = reported by a reviewer who read it, not independently re-checked;
**[I]** = inference.

## Status (2026-12-10)

Decisions by the owner, and what has been done since the review below was written:

- **Done: block-granular keys** (section 2.1) - the data service now makes only whole-block keys
  and the compensating hooks in upstream files are deleted; the upstream delta dropped from 28
  files to 22 (gotcha 52). It also found the cause of gotcha 49 (a client buffer smaller than a
  page). An independent adversarial QA pass of it is recorded in `TODO.md`.
- **Done: the shipped kernel is the tested kernel** (1.2) - one `mkKernel` in `nix/kernel.nix`;
  the `kernel-identity` check fails if any suite's nodes boot another. The btrfs control suite
  and the KMSAN check are the deliberate variants.
- **Done: a check that evaluates the NixOS modules** (1.4) - `modules-eval`; the modules now use the
  fork's userspace and module and do nothing until enabled. README snippets corrected.
- **Done: cleanup** (1.8) - `doc/wip/`, the worktrees, the sibling branches and older backup refs
  removed (archived as bundles under `~/.cache/pnfs-archive-2026-12-09/`).
- **Declined: a LICENSE** (1.1; private project) and **softening `kernel.nix`'s 6.18 check** (1.3; the
  throw is wanted - other kernels are unsupported).
- **Done (second adversarial pass, 2026-12-10):** the client's recursive `invalidate_lock`
  (`encoded-lockdep`, a check that boots a lock-validator kernel; the `->read_folio` expansion hook is
  moved to the fault handler, where the lock is free - `doc/gotchas.md` 53), the btrfs control backend's read
  descriptor (54), a forged WRITE to a filesystem that is not served (55: it could BUG the server on the
  next read of the file), the locking race test (`encoded-move`), stale test code, and the figures in
  gotchas 49. Each has a test that was shown to fail before and pass after.
- **Decided by the owner, documented, not changed:** the data service serves a stored frame whole - a
  reader can decode the old bytes outside the live range after an overwrite or truncate - and keeps
  serving a partly-live key (`doc/security.md`); the zero-fill past a request's end is the peer's word
  (`doc/security.md`); **the block-size < page-size mitigation is kept**. The sector-granular-key
  migration question is still the owner's and nothing was added for it.
- **Still open from section 1:** drop `CLAUDE.md` from the shipped patch and split the promote
  commits (1.5), the smaller hook reductions (1.6), re-measure the README throughput (1.7, the README
  now says they are unmeasured here), and tag the release (1.9).

## Verdict

1. **Release on v1.39.7 and 6.18.66. Do not move to upstream Rust yet** (section 4).
2. **Before releasing, do the small things in section 1.** They are fixes, deletions and
   packaging, each low-risk; two of them are things a release should not ship without
   (a licence file, and a shipped kernel that is the tested kernel).
3. **The largest simplification available is block-granular keys** (section 2.1). It
   deletes about 290 lines of hooks and the whole class of bugs in gotchas 42/43/49, but
   it changes the wire contract for a file's tail and wants both suites re-run. It is
   the right change; whether it is a *pre*-release change depends on how much you want
   to re-test.

## 0. Found and fixed during this review

| What | Evidence | Where fixed |
|---|---|---|
| `LAYOUTTRYLATER` stalled every I/O on a declined mount for minutes | 1 MiB write 180 s, read 376 s [V]; the client's own comment says it retries [V] | gotchas 47; `encoded-tls` |
| A reconcile hot loop on any file with a sector-granular tail after a compression change | `data_update_fail` +3.4 M/s, pending work stuck for good [V] | `reconcile:` commit; `encoded-move` |
| An evacuating mover could not move such a key once a codec was wanted | `evacuate` hung [V] | `write:` commit; `encoded-move` |
| `bc_ds_write_async` leaked the unit buffer on two failure paths | contract in the function and its caller; paths do not run `->release` [V] | `b9ebf0bc2` |
| A failed data-service start put port 0 in the layout; the client does not check the port | `encoded_ds_start()` result ignored; no `port` check in the client [V] | `b9ebf0bc2` |
| `PNFS_BCACHEFS_LAYOUT` depended on `NFS_V4` but is built under `NFS_V4_1` | Makefile [V] | `b9ebf0bc2` |
| Encoded writes at 512-byte blocks store a wrong tail | 32/54 runs, 0/18 at 4096 [V]; reproduced again through a client write | no layout is offered below page-size blocks; gotcha 49 stays open |
| **`mkpatch.sh`'s hand-kept file list dropped `fs/nfsd/export.c`** — the third time | kprobe: the check was never called [V] | list removed; gotcha 50 |
| `sec=krb5` + `pnfs` on an encoded-extent filesystem now refuses the export | `nfsd4_check_layout_flavors()` | `encoded-tls` |
| The stock `bcachefs fsck` calls the fork's reconcile entries incorrect | the final fsck of `encoded-move` (`extent_io_opts_not_set`) [V] | the flake builds the tools from the patched tree; gotcha 51 |
| nixpkgs' own tools build did not apply to the fork's source | `fs/vfs/fs.h` hunk failed [V] | carry upstream `adef3bf68` |

## 1. Before the release

Ordered by value for effort. None needs a design decision.

1. **Add a `LICENSE`.** There is none; the README says GPL-2.0, the patches carry a few
   SPDX lines, the Nix and C test sources carry none. [V]
2. **Ship the kernel you test.** `packages.kernel` (`nix/kernel.nix`) and the kernel the
   suites boot (`nix/tests/kernel-bed.nix`) are different derivations. [V] The shipped
   one is never booted with the layout: `promote` and the module checks use it and do
   not exercise the layout. One `mkKernel { btrfs, kmsan }` in `kernel.nix`, used by both,
   makes the tests test the artifact. (Changes derivations, so re-run the suites.)
3. **Pin the kernel series, don't guess it.** `kernel.nix` hard-fails if the *consumer's*
   default kernel is not 6.18.x. [V] Use `linuxPackages_6_18` (it exists) and keep the
   throw as a backstop, plus a cheap check that the patch applies to that source.
4. **Check the NixOS modules at all.** Nothing evaluates `nixosModules.server` or
   `.client`; only `flake.nix` mentions them. [V] A `nixosSystem` that imports both and
   forces its `toplevel.drvPath` is a 40-line check. The README's usage snippet puts
   `imports` inside a flake `inputs` block, and the server module never sets
   `boot.supportedFilesystems`, so a mount pulls in the *stock* `bcachefs-tools`. [R]
5. **Fix the bcachefs-side packaging.** Drop `CLAUDE.md`'s deletion from the shipped patch
   (168 lines) [R]; split the two `promote` commits (`ebda6f7de`, `3863aaffe`) into a
   second patch — they do not touch `encoded_extent.c` and nothing here needs them [R];
   squash the series (the commit/revert pair cancels). Send the durability-0 fix upstream
   on its own.
6. **Shrink the bcachefs hooks that are free to shrink.** Fold the 17th write flag into the
   existing bitfield instead of widening `u16` to `u32` (`write_types.h`, `write.h`; about
   24 diff lines) [R, I]; put the `!CONFIG_ENCODED_EXTENT_CODECS` stubs in a new
   `fs/encoded_extent.h` so `init/fs.c`/`vfs/fs.c` need unguarded calls only; restore
   `bch2_check_range_allocated`'s original three-line signature and just drop `static`.
   Drop the eight fork errcodes for `-ENODATA` plus the existing `out->refusal` code
   (this also removes a collision with upstream master's own 624). [R]
7. **Re-word the README's "Status".** The 2.3–2.7 GB/s figures were measured on 6.18.50 and
   nothing asserts them (`perf_best(...) > 0` is the only check). Re-measure on 6.18.66 or
   say they are unmeasured here. It also says "two suites"; the flake has 14 checks. The
   README and TODO both describe a data-service `COMMIT` procedure that does not exist
   (the program has NULL, PROBE, READ, WRITE). [V]
8. **Clean the tree.** Delete the root `*.log` files and `bench-compare.md`, `doc/wip/`
   (7.6k lines of a landed-or-abandoned experiment), and the stale worktrees and backup
   branches; track or delete `doc/review-rwm.md`; decide on the untracked `.githooks/post-*`
   (they are stock git-lfs stubs and only matter if the 7.3 GB corpus stays). [R]
9. **Tag it** and say in the README how to rebuild `linux/` and `bcachefs-tools/` from the
   two patches; the 134 doc references to those paths mean nothing to an outside reader.

## 2. Simplification and unification

### 2.1 Block-granular keys (the big one) [R, I] - DONE, see doc/gotchas.md 52

The text below is the review's proposal as written; what was built differs in two ways the
review did not see: the size check needs `i_rwsem` (the pagecache block lock is shared among
writers, so it excludes none of the ones that matter), and NFS itself extends many partial
writes to whole pages, so fewer writes fall back than "sub-block writes go to the MDS" suggests.
The deletions and the client's front/back-pad removal are as described.


Everything in gotchas 42, 43 and 49 has one root: the fork's encoded writes end an
extent key at a *sector*, which upstream never does, so every consumer that assumes
block-granular keys has had to be found and patched one at a time (writeback, the mover
decode path, reconcile, the as-is gate). The reviewers' read of the code is that the
protocol does not force it: the wire already carries a block-padded frame, `i_size` is
byte-exact and clamps the key's recorded end, and a key may cover the whole last block
with the file's own zeros past EOF — as upstream's own writeback does. The change is
about 8 lines on the server (set `live_size` to a block multiple; refuse a mid-block
start or an end that would overwrite real data past it) and removes the client's
front-pad and read-back machinery (about 150 lines, unmeasured).

What it deletes: the loosened as-is gate, `as_is_only`, `bch2_bkey_live_whole_blocks`,
`bch2_folio_dirty_partial_blocks`, and the two reconcile exemptions added this round. What it
costs: sub-block writes in the middle of a file fall back to the MDS. It would **not**
fix gotcha 49 (at 512-byte blocks sectors *are* blocks). Re-run both suites and the three
`encoded-*` checks; they are what would catch a mistake.

### 2.2 Kernel side

- **Name it for what it is.** The layout is filesystem-agnostic and has a btrfs backend, but
  the files, Kconfig symbols and debugfs directory are `bcachefs_*` /
  `PNFS_BCACHEFS_LAYOUT` / `LAYOUT_BCACHEFS_ENCODED`. Rename to `encoded_extent` (keep the
  value 6 and a compat `#define` for the out-of-tree backend). About 20 files; mechanical;
  **after** release. [R]
- **Dead and near-dead code.** A `kvzalloc(unit_max)` immediately freed on every write
  request; an 8-connection pool whose default is 1 and which nothing sets; five
  counters nothing asserts on and about fifteen that only appear in log prints; a
  `bc_sync` that only counts. About 250 lines, all deletions, none behaviour. [R]
- **Debugfs by table, not by hand.** 59 entries registered one at a time (about 90 lines). [R]
- **One decision point for "decline".** The three server declines and about a dozen client
  fall-back returns are scattered and count inconsistently. One server function and one
  client `bc_lseg_usable()` (about 40 lines). [R]
- **Four descriptor structs for two concepts**, copied field by field in three places; the
  layout version and address-size constants exist twice. [R]
- **The btrfs backend** is a control for the test suite: 436 added lines, including
  `ioctl.c` surgery that conflicts with stable updates. Keep it for this release (it is
  the control); make it a separate optional patch afterward. [R]

### 2.3 The data service's transport

The data service is a custom RPC program with its own port, thread pool and a hand-built
authentication path (about 1.9k lines across `encoded_ds.c` and `bcachefs_ds.c`). It
cannot speak TLS or GSS, which is why those mounts are declined or refused. A design that
carried the unit descriptor as an NFSv4.2 op over the existing session would inherit TLS,
krb5, stateids, port 2049 and nfsd's threads, and would delete roughly 800 lines. It would
also edit `nfs4xdr.c` and `nfs4proc.c` on both sides, the files most likely to conflict
with every stable update. **A v2 transport swap; not before this release.** [R, I]

### 2.4 Tests and tooling

- **`mkpatch.sh`** is fixed (no list; section 0). `mkpatch-tools.sh` guesses its base from
  `origin/master`; take it from `flake.lock` instead. The `baseline` tag is the same
  commit as `v6.18.66`. [R]
- **Boilerplate.** `bcachefs.nix` (2.8k lines) and `btrfs.nix` (1.3k) share about 515 lines
  verbatim and 18 helpers; `counter`/`ds_counter`/`no_kernel_complaints` and the
  fsck-at-the-end block are re-implemented in each small check; the same nine-line C-tool
  derivation appears eight times. A `nix/tests/lib.nix` (a Python prelude, `mkCTool`,
  `commonNode`, `mkSuite`) saves roughly 500–650 lines. **After** release; the suites are
  what protects the release. [R]
- **Research scaffolding** (`promote-bench`, the extra `profiles.nix` rows, the
  `pgUnitsSweep`/`wedgeRepro`/`walkProbe` flags, about 700 lines) belongs in a `research/`
  subtree rather than the shipped checks. [R]
- **The corpus.** 7.3 GB in git-lfs, and only one 737 MiB file is read. GitHub tarballs
  contain LFS pointers, not data, so a consumer's corpus checks cannot run. Ship one file
  or a fetch step. [R]
- **`doc/gotchas.md`** is 50 entries in one list. Split it: how it works / lessons /
  fixed bugs (a changelog) / open. [R]

## 3. Do not change before the release

Working code that every review independently called fine: the layout-type-plus-MDS-fallback
design and the `hdr->pnfs_error` path; the async chained unit walk and zero-copy page path;
`-ENODATA` meaning "not served encoded"; the authorisation (`svc_set_client` + `nfsd_open`);
wire v3 and the one-descriptor-per-direction layout body; the 30 s down window; the
readahead/`pg_test` boundary hooks; the localio verifier; and, on the bcachefs side, re-validating
the pick that was actually read, the page-cache flush before an encoded read, the per-inode
write point, and the retry bail-out.

## 4. Is the Rust port far enough along to switch?

**Not yet. Stay on a v1.39.x tag.** [The table and the gone-files list are counted from the clone, V; the rest is the reviewer's, R.]

Upstream is not "porting"; it has **finished** the rewrite on an untagged branch, and the
C is gone:

| (`fs/`, excluding `fs/vendor`) | C and headers | Rust |
|---|---|---|
| `v1.39.7` (the tag we are on) | 309 files, 156,792 lines | 36 files, 9,401 lines (5.7 %) |
| `origin/master` (4286 commits later, 2026-12-07) | **0 files** | 399 files, 189,530 lines |

- Every upstream file this fork edits except `fs/Makefile` is gone from master [V] - ported to Rust
  and deleted between 2026-11-03 and 2026-11-13 [R] (`write.c`, `read.c`, `update.c`, `pagecache.c`, `buffered.c`,
  `direct.c`, `vfs/fs.c`, `errcode.h`, `opts.h`, the write-flag headers). The functions
  `encoded_extent.c` calls (`bch2_read_extent`, `bch2_write_inode`,
  `bch2_disk_reservation_add`, `bch2_checksum_bio`) no longer exist; there is no stable C ABI
  to link against. **A rebase onto master is a rewrite of the bcachefs half in Rust**, estimated
  at 15–25 engineer-days plus 1–2 days a week while tracking.
- **The C-only build is gone** (`e632f6953`, "rust: make it a hard dependency", the day of v1.39.7).
  It needs rustc ≥ 1.89, bindgen, and uses the kernel's own `kernel` crate only from 7.4; on
  6.18 it builds a vendored copy, so the kernel need not have `CONFIG_RUST`. Kernel floor 6.16.
- **No release.** The last tag is v1.39.7 (2026-10-04); the previous cadence was roughly weekly.
  The Changelog stops there. Master ships as daily DKMS snapshots; about 60 commits a day, and
  `unsafe` in `fs/*.rs` grew from 332 to 1666. Kconfig still says EXPERIMENTAL. The next tag is
  probably 1.40 [I].
- **The NFS side stays C regardless.** `fs/nfs`, `fs/nfsd` and sunrpc have no Rust abstractions;
  only the bcachefs backend (`encoded_extent.c`, ~1.3 k lines, plus the hooks) is in question.
- **Decision criteria for switching:** a tagged release with the Rust data path and a Changelog
  entry; two weeks without a data-path revert; a verified build against 6.18.66 on the vendored
  stack; and ideally an upstream-stated hook point for out-of-tree encoded-extent ops.
- **What to do now that makes the eventual port cheaper:** the hook reductions in section 1.6
  (fewer upstream lines to re-implement), and routing `encoded_extent.c`'s five touchpoints
  (lookup, raw read, raw write with a crc, inode update, reservation) through one small
  internal shim so a port re-implements about six functions. And say in the release notes that
  the bcachefs half is pinned to v1.39.7 and that moving past it means a Rust port.

Sources: upstream's own statements ([The Register, June 2026](https://assets.theregister.com/2026/06/19/202612/),
[bcachefs.org](https://bcachefs.org/)); the clone's `origin/master` history; mainline removed bcachefs in
2025-09, so it is consumed as DKMS.
