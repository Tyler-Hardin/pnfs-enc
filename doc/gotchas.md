# Things that only showed up by running

Every entry here cost time to find and is cheap to avoid. Most are properties
of the kernel interfaces this rides on, not of this code. The numbers are the
position in this list, and `nix/tests/` refers to them by number.

1. The layout body needs its *own* opaque length prefix, or the client reads the
   first four body bytes as the length and the feature never works at all.

2. `pnfs_curr_ld->sync` is called with no NULL check from `nfs_wb_all()`, so a
   driver without `.sync` jumps to address zero on the first write.

3. Kernel buffers need `iov_iter_kvec()`, not `iov_iter_init()`; the latter
   builds a *user* iovec iterator and the copy faults with `-EFAULT`.

4. `rpc_version.counts` and `rpc_program.stats` are incremented unguarded by
   `call_start()`: both must exist or the client oopses writing to address 4.

5. The data service must bind IPv4 *and* IPv6, and must not start before
   `inet6_init()` - hence lazy start on the first LAYOUTGET.

6. `probe` must refuse an uncompressed extent exactly as `read` does.

7. A completed encoded write must set `hdr->verf.committed`, or NFS walks a pnfs
   commit path the driver does not have - and answering `NFS_FILE_SYNC` without
   syncing anything hides a lost acknowledged write instead. The honest answer
   is reachable now: `pnfs_mark_request_commit()` dereferences a NULL `cinfo->ds`
   for a driver with no commit hooks, which is why asserting `FILE_SYNC` used to
   be load-bearing rather than lazy.

8. A hardcoded codec check *looks* like it works; only the codec-table A/B shows
   whether the lookup is real. Keep that test.

9. The data path has to be asynchronous, with per-call contexts freed in
   `rpc_release`.

10. bcachefs's `compression` option is not accepted at mount time in this
    version ("set via sysfs opts dir") - set it at format time, or every extent
    is uncompressed and every encoded read is refused.

11. bcachefs stores a compressed payload block-padded, with the exact length
    inside the codec's framing; a peer's frame must be padded to `block_size`
    (and the checksum covers the padded unit) or the write is refused.

12. A client and server that disagree on the RPC authentication flavor is
    invisible until the *server* checks it. The data service's RPC client was
    created with `RPC_AUTH_NULL`, which no one could notice while the service did
    no authorization; the moment `fh_verify`/`check_security_flavor` ran, the
    export's `sec=sys` refused every read and write with `NFS4ERR_WRONGSEC`
    (10016). The service logging the raw status is what made it a five-minute
    diagnosis.

13. Opening a file on the server can break the *client's own* delegation. The
    layout holder holds a delegation on the file it is writing through the data
    service, so `nfsd_open`'s lease break recalls it from the very client blocked
    in writeback and fails with `nfserr_jukebox` (10008) - the first writes
    succeed, then every one after the delegation is granted fails. nfsd's
    `NFSD_MAY_NOT_BREAK_LEASE` is the answer (`COMMIT` uses it for the same
    reason).

14. `sync(2)` is not a durability barrier for NFS. There is no `->sync_fs`, and
    `ksys_sync()` wakes the async flusher first, which writes the pages out
    *unstably* (`WB_SYNC_NONE` clears the stable level) before the sync
    writeback reaches them - so the "write back stably" pass finds nothing to do.
    `fdatasync(2)` on the file is the barrier: it writes back and then COMMITs. A
    durability test has to use it, or `sync -d FILE`.

15. The client only asks for a stable *write* in narrow shapes, and the tests
    need all of them: the mount must be `write=lazy` (with the default `eager`,
    `nfs_writepages()` never computes a stable level for a plain fsync), and the
    range must fit in one pgio - a writeback that spans more than one sets
    `pg_moreio`, and `nfs_generic_pgio()` drops `FLUSH_COND_STABLE` for it. The
    common writeback shape is unstable and durable only after the COMMIT.

16. A commit checks the server's write verifier against the one the write
    carried, and rewrites the data if they differ. The data service therefore has
    to hand out *nfsd's own* verifier (`nfsd_copy_write_verifier()`) - the same
    value the MDS's own WRITE/COMMIT replies carry - not a value of its own, and
    not nothing: zeros mean the compare never matches and every page is
    rewritten forever.

17. bcachefs's encoded write updated the btree inode's size but not the
    in-memory VFS inode's, so a file it extended read as empty: to a GETATTR, to
    a read, and to the NFS client, whose own size was then clobbered back to zero
    on the next revalidation. `i_size_write()` under `i_lock` is what the
    buffered path does. The test that caught it compares the size on both sides,
    because two empty files hash the same - a digest-only check passes vacuously.

18. A backend may refuse a perfectly well-formed unit: bcachefs pads the payload
    to the block size and refuses it when the padding is not *smaller* than the
    unit, so a one-block encoded unit can never be served. Tests that want a
    stable write need a unit of a few blocks (64 KiB does for both backends), and
    a small write falls back to the MDS exactly as intended.

19. "The backend updated the inode" is three separate things on bcachefs: the
    btree key, the in-memory `bch_inode_info`, and the VFS inode. The encoded
    write updated the first only, which cost two separate bugs - the VFS `i_size`
    (a file that read as empty) and then the VFS mtime/ctime (a second client
    serving a stale copy, because nfsd's change attribute for this filesystem
    *is* the VFS ctime - it publishes no change cookie). One mechanism covers all
    of it: `bch2_inode_update_after_write()` with the attribute mask, which is
    what every other bcachefs inode update does after its commit.

20. A write that bypasses the page cache has to invalidate it, or the *server*
    serves the old contents: the MDS reads through the same page cache, so an
    NFSv3 client (or any fallback read) asks nfsd, nfsd asks the cache, and gets
    data the btree no longer has. bcachefs's own O_DIRECT path is the model
    (`bch2_pagecache_block_get` + `bch2_write_invalidate_inode_pages_range`);
    btrfs's encoded write already did it. A two-client test only sees this
    because one of the two readers must go through the MDS - give the second
    client an NFSv3 mount and it falls out immediately.

21. A delegation does *not* need breaking by the data service, because every
    write has to open the file on the MDS first, and *that* open breaks it (the
    writer's own RPC gets JUKEBOX and retries after the recall). The
    `NFSD_MAY_NOT_BREAK_LEASE` in the data service's open is therefore not a
    coherence hole. Layouts are recalled separately and already:
    `nfsd4_insert_layout()` recalls another client's layout for the same file,
    which `disable_recalls = true` does *not* disable - it only skips the layout
    lease.

22. A codec name arrives from a peer and ends up in a `request_module()` call,
    so it is a name handed to modprobe by a remote decision: character-validate
    it first (it has to be able to be part of a module alias) and rate limit
    repeats, or a layout naming a hundred codecs becomes a hundred modprobes.
    Making it observable was the other half - a counter of asks is what lets a
    test distinguish "loaded on demand" from "was already there".

23. The two halves of "which codec?" are asked by different sides and want
    different scopes. The server asks what *this filesystem* stores, so its
    answer must come from the filesystem (`encoded_extent_ops->codecs`) - a
    registry keyed by layout type cannot answer it, because two filesystems under
    one layout type have different numbering. The peer asks who implements a
    *name*, which is inherently per layout type. Conflating the two is what made
    "two backends at once" look like a registry-keying problem.

24. An RPC reply buffer is sized by the *procedure table*, not by the request.
    `p_replen` becomes `rq_rcvsize` in `call_allocate()`, `xprt_sock` receives
    into exactly that much (`xs_read_xdr_buf()` returns `-EMSGSIZE` past it), and
    a request that asks for more than the table reserved gets a truncated reply
    that no decoder can tell from a transport failure. The client asked for a
    whole unit's payload while the table still reserved 128 KiB, so every
    bcachefs extent compressing by less than 2:1 was served, truncated and
    quietly re-read through the MDS - with no wrong bytes, no error and no
    counter to say so. The fix makes the request and the reservation one number,
    and then removes the reservation's role entirely: `rpc_prepare_reply_pages()`
    receives the payload into the caller's pages (what an NFS READ reply does
    with the pages it is reading into), so `p_replen` is the head alone and the
    bound is the wire's 2 MiB. The header size there is in XDR *words*, not
    bytes - passing bytes puts the payload 120 bytes into the wrong place,
    silently, which is a mistake worth having made once.

25. "The backend updated the inode" has a *fourth* face on bcachefs (item 19
    named the other three): `bi_sectors` in the btree, `ei_inode` in the
    in-memory inode, and the VFS inode's `i_blocks` are all separate, and only
    `bch2_i_sectors_acct()` moves the last one - which every other write path
    calls in its completion and the encoded path, having no completion of its
    own, did not. The file was right; `stat` reported zero blocks, quota saw
    nothing, and the next truncate underflowed the count and was counted as an
    fsck error. Assert the *number*, not just the data: `stat -c %b` against the
    size is two lines and would have caught it the first time.

26. A unit is read with **one bio**, and the bio layer's vector pool stops at
    `BIO_MAX_VECS` = 256 pages, i.e. 1 MiB: asking for more `BUG()`s inside
    `bvec_alloc()`, in a request path, and takes the serving thread with it. The
    client reads that as a timeout, backs off for `BC_DS_DOWN_SECS`, retries and
    dies again, so one oversized unit turns into a wedged service and an
    87-second read - with every *other* read silently falling back to the MDS.
    The wire can carry 2 MiB (`ENCODED_DS_MAX_PAYLOAD`) and the *write* path can
    store 2 MiB units (a bio with a caller-supplied vector table), but the read
    path cannot read one, so a filesystem formatted at 2 MiB can hold units the
    data service can never serve. bcachefs's own compression path clamps to
    `BIO_MAX_VECS * PAGE_SIZE` for the same reason; the encoded read path did
    not, and now does. Above the ceiling it reports a `unit_max` of 0, which
    means *this filesystem cannot be served at all*: the server offers no layout
    (`NFS4ERR_LAYOUTTRYLATER`), the client reads through the MDS from the start
    instead of paying a refused call per read, and the backend logs once with the
    option, the value and the fix. A unit size is a format-time option, so
    getting this wrong costs a reformat.

27. The kernel's NFS client defaults are the ceiling, and neither is obvious:

    - `sunrpc.tcp_slot_table_entries` is **2**: at most two outstanding RPCs per
      transport, for the mount *and* for the data service's own RPC client, which
      is a transport of its own. Two units in flight is the throughput of two
      units in flight, whatever the link does.
    - `/sys/class/bdi/<nfs-bdi>/read_ahead_kb` is **128 KB**: a window that never
      has a second request ready to fill the slots the first change opens.

    Measured together on one cold 1.06 GiB file over Google Cloud network
    storage: an `md5sum` fell from 28 s to 3.3 s (2.0 s of that is md5sum's own
    hashing), a raw read from 28 s to 1.99 s (~570 MB/s single stream, 683 MB/s
    with eight readers). Neither setting alone does anything. And because the
    data service's requests are sized from `max(unit_max, rsize)` when
    `pg_units` is 1, the default readahead lands requests ~4x smaller than a unit
    and `ds_read_wasted` runs ~3.8x - which is what `ds_read_wasted` exists to
    show.

28. Requests and encoded units are different lengths, and the service charges
    per unit. A request that ends inside a unit makes the next request fetch that
    unit again: measured in production, with 1 MiB requests over ~944 KB units,
    **1.8 service calls per stored unit and `ds_read_wasted` 0.68** - about 45%
    of the service's work spent re-fetching what a neighbouring request had
    already pulled. The request size is the driver's `pg_bsize`, set by
    `bc_pg_bsize()` in units of the layout's `unit_max`; the old
    `max(unit_max, rsize)` degenerates to exactly one unit precisely when
    `unit_max == rsize`, which is one of the commonest configurations. Sweep
    `/sys/kernel/debug/pnfs_bcachefs/pg_units` (1 = one unit per request; 4-8
    amortises the straddle) and judge it by `ds_read_wasted` and the service call
    count, not by throughput alone.

    Measured on the deployment-shaped bed: it is not free. A request cannot be
    bigger than the read that asked for it, so a reader with rsize-sized I/Os
    sees no effect from 1 to 16 at all; and where it does take effect, above 4 it
    *loses* - 865 to 490 MB/s direct, 871 to 450 buffered - because the walk is
    one unit deep, so units in flight = requests in flight, and a bigger request
    is fewer requests. The straddle this entry is about is worth amortising only
    where `ds_read_wasted` is actually moved by it; the default is 1.

29. **A soft RPC timeout does not reconnect, so a data-service client that loses
    its connection is never rebuilt on its own.** The service's calls are all
    soft (`rpc_call_async(..., RPC_TASK_SOFT, ...)` with a 15 s `to_initval`),
    and `rpc_check_timeout()` (`net/sunrpc/clnt.c`) gives up on a soft task
    without forcing the transport down; only the *hard* path below it calls
    `rpc_force_rebind()`. If the connection has gone away without a reset being
    seen - a half-open TCP connection, a service restart, the server being
    unreachable for a while - sunrpc still believes it is connected, so every
    call after that pays the full timeout. The driver built one client per layout
    header and kept it for as long as the layout lived, so that was not one
    timeout: it was one *per unit*, and the mount's data path stayed dead while
    the service was healthy. Measured: a 737 MiB read that takes ~0.5 s warm paid
    113 timeouts in one pass and could not finish inside `timeout 60`; the
    service's own `read` counter never moved, because the requests never arrived,
    and `ss` showed the client's socket in `TIME-WAIT` with nothing established.
    Two things made it hard to see: `ds_down_skips` stayed 0 - the requests
    paying the timeout were already in flight and never consulted the window -
    and the *fallback worked*, so the file still read, just one 15 s timeout per
    request's worth of it. The driver now condemns the client on the timeout that
    sets the down window (`bc_ds_clnt_drop()`), and refuses to build one while
    that window is set (`bc_ds_clnt_get()`), so recovery is one connection per
    `BC_DS_DOWN_SECS` instead of none. Note the shape this is *not*: dropping
    packets (the suite's failure-mode test) gives a clean connect failure and
    sunrpc reconnects by itself; only a connection that looks established but is
    not needs the client thrown away.

30. **The encoded read path leaked its bounce pages, one unit per read, until the
    server ran out of memory.** `bch2_encoded_read_unit()` takes its pages with
    `bch2_bio_alloc_pages_pool()` and returned them with `bio_put()`, which does
    not return pool pages - they come from `c->bio_bounce_bufs` and have to go
    back through `bch2_bio_free_pages_pool()` (which is what the write path and
    the normal read path in `fs/data/read.c` do, before the put, because the free
    zeroes `bi_vcnt`). So every encoded unit read leaked `encoded_extent_max`:
    256 KiB by default, ~7.5 GiB over a suite run at ~30,000 units. The shape it
    presents as is worth recognising, because none of it looks like a leak: the
    server spends minutes in reclaim (nfsd stops answering, the service's threads
    sit in `kvzalloc` with its `read` counter stopped and `inflight` 0, so both
    paths look dead while the server's *own* read of the file is still fast), and
    then NixOS's `panic_on_oom` turns it into `Kernel panic - not syncing: Out of
    memory`. The OOM report is what identifies it: `Mem-Info` accounts for a few
    hundred MB out of 8 GiB, with ~7.7 GiB held by neither anon, file, slab nor
    shmem - that is `vmalloc`, and `/proc/vmallocinfo`'s caller histogram names
    the function. Fixed in `fs/encoded_extent.c`; the gated wedge arm is the
    regression case (its diagnostics print the histogram and the memory trend per
    read).

31. **The encoded read and probe paths put a restarted transaction, and the
    panic reads like a btree-lock bug.** `bch2_trans_run()` is not a retry loop.
    It is `CLASS(btree_trans)(c); (_do);` - get, run the do-block exactly once,
    put - and `bch2_trans_put()` panics when `trans->restarted` is still set. So
    a do-block that can return `BCH_ERR_transaction_restart` has to run under
    `bch2_trans_do()` (whose `lockrestart_do()` re-begins and retries it), never
    `bch2_trans_run()`. `bch2_encoded_read_unit()` and
    `bch2_encoded_extent_probe()` wrapped a lookup that restarts on btree lock
    contention in `bch2_trans_run()`, so a restart from `__bch2_encoded_find()`
    reached the put and panicked:
    `in transaction restart: transaction_restart_lock_node_reused, last
    restarted by __bch2_btree_node_get`. The comment that justified it ("a
    restart or ENOMEM can still come back synchronously ... it surfaces here and
    the caller falls back") cannot hold: the put runs inside `bch2_trans_run()`
    before the returned error is ever examined, so a restart can never surface
    through that macro. The fix is `bch2_trans_do()`, with `bch2_trans_begin()`
    moved out of `__bch2_encoded_find()` - a second begin on the success path
    advances `trans->restart_count` behind `lockrestart_do()`'s back and trips
    its success-after-restart check. This is why only concurrent reads found it:
    lock-node-reused is a *relock* restart, and a lone client never drops and
    retakes a lock under contention. The restart-injection kconfig
    (`BCACHEFS_INJECT_TRANSACTION_RESTARTS`) reproduces it deterministically,
    which is the regression arm to add.

32. **An encoded write's size update clobbered the VFS `i_size` back down
    underneath a dirty, unsynced tail from a different write, and the file
    came back truncated with no error anywhere.** This is the root cause the
    "truncated/partial writes" symptom traced back to; everything the
    descriptor-split and live-range work (the commits leading up to
    `aafecd9`) fixed was real, but none of it was this.
    `bch2_encoded_write_times_update()` finished every encoded write with
    `bch2_inode_update_after_write(trans, inode, &inode_u,
    ATTR_SIZE|ATTR_MTIME|ATTR_CTIME)`, and `ATTR_SIZE` there means
    `i_size_write(&inode->v, bi->bi_size)` unconditionally
    (`bch2_inode_update_after_write()`, `fs/vfs/fs.c`) - it copies the
    *btree's* idea of the file's size onto the VFS inode, not "extend if
    bigger". That is correct for truncate/setattr, which hold `i_rwsem` and
    the pagecache block across the whole call so nothing else can be dirtying
    the file meanwhile; the encoded write path holds neither.

    The VFS `i_size` legitimately runs *ahead* of the btree's `bi_size`
    whenever there is dirty, not-yet-written-back data: an ordinary buffered
    write extends `i_size` the moment it copies into the page cache
    (`fs/vfs/buffered.c`), long before the btree catches up at writeback.
    So an MDS write (an NFS WRITE that fell back, a local buffered writer)
    extends the file and its dirty tail sits in the page cache; a
    data-service write to a *different*, already-settled, aligned range of
    the same file completes afterwards (which it routinely does - the MDS
    write for a declined, unaligned tail is issued immediately, while a
    data-service write is queued behind a client-side compress first) and
    its size update pulls the VFS `i_size` back down to what the btree has
    actually committed so far. The dirty tail folio is now past `i_size`,
    and this filesystem's writepage zeroes and undirties whatever is past
    `i_size` on *every* call, because a folio straddling it may be mmapped
    (`fs/vfs/buffered.c`) - so the tail is not merely reported short, it is
    discarded the next time writeback visits it.

    The fix drops `ATTR_SIZE` from that call (so
    `bch2_inode_update_after_write()` never touches the VFS size) and grows
    it separately, the way `bch2_dio_write_end()` does for a write that also
    bypasses the page cache: `i_size_write(max(current, req_offset +
    req_len))` under `i_lock`. `bi_size` in the btree is still grown (never
    shrunk) through a proper `bch2_write_inode()` set-fn under
    `ei_update_lock`, which is what the rest of this file's own update
    machinery expects. `nix/sizeclobber.c`'s `clobber` mode reproduces this
    deterministically - settle a file with an fsync, extend it further
    without syncing, then force an ordinary overwrite of an earlier,
    already-settled unit and close; no race window needed, because the
    sequence alone is the trigger.

33. **[Superseded by 52: the padding no longer exists.] A sub-sector write pads itself from the request's own pages, and those
    pages are not always uptodate.** A write whose first or last sector is
    only partly covered by the request needs the rest of that sector filled
    from the file's own bytes, because the codec's frame is block-sized and
    the key it produces is sector-granular - `bc_write_step()`
    (`fs/nfs/bcachefs_layout.c`) reads those bytes straight out of
    `hdr->args.pages[]`, on the stated assumption that "the request's first
    page is the file's page cache page for them". That is true of the
    *mapping* a page belongs to, but not of whether the page actually holds
    the file's bytes: NFS only read-modify-writes a partial page when the
    file is open for reading too
    (`nfs_want_read_modify_write()`), so an `O_WRONLY` writer's folio that
    was not already cached is left not uptodate outside the bytes it itself
    wrote, and `nfs_write_end()` only zeroes what lies *past* the write
    within that folio, never what lies before it. Padding from such a page
    stores whatever the kernel happened to leave there as the file's own
    bytes - up to 511 bytes, at either end of the request, silently.

    The fix is `bc_write_padding_uptodate()`: before any unit is sent, check
    `folio_test_uptodate()` on the specific page(s) the padding would read
    from (`pages[0]` for the front pad, the page holding the request's last,
    fractional sector for the tail pad - both computable from the request
    alone, mirroring exactly what `bc_write_step()` itself would read), and
    decline to the MDS - whose own read-modify-write goes through the
    server's page cache and btree instead, and is always correct - rather
    than guess. `nix/sizeclobber.c`'s `padding` mode reproduces this without
    any race: open fresh, write a sector-misaligned length, close, and read
    back through a second mount; there is nothing of the file's own for the
    writer to have read first, so the page is never uptodate and the bug (if
    present) always fires.

    `write_declined_notuptodate` (debugfs) counts how often this gate fires;
    nonzero on a healthy mount is not itself a problem - it is the same
    "this range costs the recompression the path exists to avoid" trade
    `write_declined_notcache` already makes for direct writes.

34. **A read whose walk stopped at the client's own cached `i_size` used to
    report a confident, complete success - even when that cached size was
    stale.** `bc_read_pagelist()` bounds how far it asks the data service to
    walk by `min(request end, i_size_read(inode))`, which is right as far as
    it goes: a read request is page-granular and routinely reaches past the
    real end of file, and the bytes past it are not the file's. But the
    completion used to unconditionally set `hdr->res.count = hdr->args.count`
    and `hdr->res.eof = false`, zero-filling everything from the walk's stop
    point to the request's end regardless of *why* the walk stopped there. If
    the client's cached `i_size` was stale low - another client or process
    had extended the file and this one had not revalidated since the
    request's pages were chosen - the bytes past it were not holes, they
    were real data this driver simply never asked for, and reporting them as
    a zero-filled, complete, successful read gave nothing downstream any
    reason to doubt it.

    The fix (`bc_read_finish()`) reports a genuinely short read instead:
    `res.count` is exactly how far the walk actually reached, and `res.eof`
    says so truthfully. `nfs_readpage_result()` - reached through
    `pnfs_ld_read_done()` calling `hdr->mds_ops->rpc_call_done()`, which for
    a read is exactly that function - already knows what to do with a short,
    non-eof read: `nfs_readpage_retry()` sets `hdr->pnfs_error = -EAGAIN` for
    a non rpc-based layout driver's task, which `pnfs_ld_handle_read_error()`
    turns into `pnfs_read_done_resend_to_mds()` - a real, authoritative
    GETATTR-backed read through the MDS, the identical mechanism every other
    pnfs read failure in this driver already uses. A genuine EOF, reported
    truthfully, is handled the same way any ordinary NFS read's last page
    always is - nothing above this driver treats the two differently, which
    is the point: this driver no longer has to tell them apart, only report
    which one it actually saw. `ds_read_ambiguous_eof` (debugfs) counts how
    often the walk stopped short of the request; nonzero on a healthy,
    single-reader mount is unremarkable (every real end-of-file is one of
    these) and the number to watch is whether it moves *far more* than files
    actually ending there would explain.

35. **Two calls to `bch2_bkey_pick_read_device()` for one encoded read can
    legitimately disagree, and the descriptor used to be built from the
    wrong one.** `__bch2_encoded_find()` picks a pointer to validate and
    describe the unit from; `bch2_read_extent()` (reached through
    `__bch2_encoded_read()`) picks again, independently, to decide which
    device the bytes actually come from. For an extent with more than one
    pointer the two picks are not guaranteed to agree:
    `bch2_bkey_pick_read_device()` is latency-biased and partly random
    between equally-good candidates, `narrow_crcs` rewrites one pointer's
    crc in place, and a promoted or differently-recompressed replica can
    carry its own compression and checksum type for the same live range. The
    descriptor handed to the peer was built from the *first* pick while the
    payload on the wire came from whatever the *second* pick actually read -
    silently, for any extent with more than one replica.

    The fix factors the validation both picks need
    (`bch2_encoded_unit_from_crc()`) into one function and runs it twice: once
    on the lookup's pick, as before, and again on `rbio->pick.crc` - the
    pointer the read path actually used - once the read completes. A crc
    either call would have refused is refused identically wherever it turns
    up, and the descriptor now always describes the bytes that are actually
    on their way to the peer.

36. **The data service's PROBE procedure leaked the file it opened, on every
    successful probe.** `encoded_ds_proc_probe()`'s cleanup was `if (ret)
    encoded_ds_close(&f);` with no corresponding close on the success path -
    a probe that worked kept the `struct file`, and the inode it pinned,
    forever. Nothing but `dsprobe(1)` calls PROBE today, so this cost a
    reference per manual probe rather than per request, but the shape is the
    same bug class as the bounce-page leak in #30: a success path with no
    cleanup of its own. Fixed by closing unconditionally, immediately after
    the backend call, before any of the remaining failure sites - the same
    shape `encoded_ds_proc_read()` already used.

37. **`bc_ds_clnt_create()` resolved the data service's address in
    `init_net` while building the RPC client in the mount's own network
    namespace.** `rpc_pton()` only consults its `net` argument to resolve an
    IPv6 link-local address's zone id to an interface
    (`rpc_parse_scope_id()` -> `dev_get_by_name()`), and interface names are
    scoped to a netns - so a mount whose `cl_net` is not `init_net` (a
    container, any netns-isolated mount) would have that lookup either fail
    to find the interface or, worse, resolve a same-named one that means
    something else in `init_net`, and connect the data service to the wrong
    link without any error. Fixed by resolving against `clp->cl_net`, which
    is what the rest of the function already builds the client against.
    Narrow - it only bites a link-local address on a non-default netns - but
    silent in both directions it can go wrong.

38. **[The loosened gate this concerns is gone: 52.] The move path (rebalance, copygc) stopped reclaiming a trimmed encoded
    extent's dead space, because of a gate meant only for the data
    service.** `bch2_write_prep_encoded_data()`'s "write the whole extent as
    is" gate used to be `uncompressed_size == live_size` - the live range is
    the *whole* frame, nothing to reclaim by decompressing. Loosening it to
    `offset + live_size <= uncompressed_size` (a live range that is only a
    *prefix* of the frame) is right for the encoded-extent serving path,
    whose key legitimately stops short of the frame it wrote - but the
    change applied to *every* `BCH_WRITE_data_encoded` caller, including the
    move path (`fs/data/update.c`), which sets that flag but never
    `BCH_WRITE_encoded_only`. A trimmed key the move path picked up (an
    encoded write's own key, trimmed again by a later write into part of
    it) used to be decompressed and recompressed, reclaiming the dead frame
    space the trim left behind; with the loosened gate it was copied as-is
    forever instead. Every unit this workload writes is a partial frame by
    construction (the front/tail padding described in #33's write path), so
    this was not a one-off but permanent space amplification. Fixed by
    gating the loosened condition on `BCH_WRITE_encoded_only` and keeping
    the original, strict equality for everything else.

39. **[The `bc_expand_read_folio()` half is gone: it deadlocked in principle and lockdep
    found it, 53. `bc_readahead_expand()` stands.] Reads wasted ~68% of the bytes they fetched for a sequential reader,
    because requests routinely straddled a unit instead of landing on its
    boundary.** `bc_pg_bsize()` sizes a request to a whole number of units,
    but `nfs_generic_pg_test()` cuts a batch by byte *count* from wherever it
    happened to start - a batch starting at file offset 512 KiB still cuts
    at 1.5 MiB, 2.5 MiB, ... whole units, never aligned with where a unit
    actually starts. A request that ends inside a unit makes the *next*
    request re-fetch that same unit from its own start (`bc_read_done()`'s
    unit walk has no memory of what a neighbouring request already pulled),
    which `ds_read_wasted` measures and #27/#28 document - but for a
    workload that reads whole files sequentially, every one of those bytes
    is wanted and read again moments later: nothing is wasted at the
    application's read() calls, only at the data service, which pays a full
    unit's cost (a btree transaction, a checksum, a decode) a second time
    for bytes it already served.

    Two pieces fixed it, both read-only and additive - nothing about the
    unit walk, the decode path or the MDS fallback changed:

    - `bc_readahead_expand()`, hooked into `nfs_readahead()` through a new
      `->expand_readahead` layout-driver op (`pnfs_expand_readahead()`,
      pnfs.h), widens a readahead window's *trailing* edge out to the next
      unit boundary using the kernel's own `readahead_expand()`
      (mm/readahead.c) - the same primitive btrfs and squashfs use to read a
      whole compressed block. Trailing edge only: `readahead_expand()`
      aborts its *entire* call, leading and trailing both, the moment it
      finds a folio already present while walking the leading edge - and
      for a sequential reader the pages behind a request are routinely
      already there, so attempting the leading edge first would silently
      defeat the trailing one on every call that matters. One window ending
      aligned is enough: the next one starts where this one ended, so a
      sequential reader converges to fully aligned requests after its first
      window.
    - `bc_expand_read_folio()`, hooked into `nfs_read_folio()` through
      `->expand_read_folio` (`pnfs_expand_read_folio()`), covers the case
      `->expand_readahead` structurally cannot reach: mmap's own read-around
      (`do_sync_mmap_readahead()`, filemap.c, taken whenever the mapping was
      not given `MADV_SEQUENTIAL`) recentres every sync readahead on the
      current fault rather than continuing forward, and once that recentred
      window's own start lands on an already-cached page - which happens on
      every window after the first, for a sequential reader - the kernel's
      bulk allocator (`page_cache_ra_order()`) stops at that first present
      folio and allocates *nothing*, so `->readahead` is never even called
      for an empty result. The single folio that still needs filling falls
      through to `nfs_read_folio()` instead, where `->expand_readahead` can
      no longer act - the folio has already left the only `readahead_control`
      that existed. `bc_expand_read_folio()` fires a best-effort,
      asynchronous fetch for the rest of that folio's unit through
      `page_cache_ra_unbounded()`, which (unlike `readahead_expand()`)
      tolerates a present folio in its range - it flushes whatever
      contiguous batch it already has and skips past the gap instead of
      aborting - which is what makes it safe to call for a range that
      includes the already-locked, already-present folio `nfs_read_folio()`
      itself is about to fill.

    Measured on the deployment-shaped bed (sequential whole-file reads, one
    small-file loop and one large mmap'd file): waste fell from the
    unaligned baseline to under 4% for the mmap arm and under 0.02% for the
    small-file arm, with `ds_read_ok` still advancing (the encoded path is
    still the one serving the read) and every byte read back verified
    correct. `nix/seqread.c` is the regression test; it is not a substitute
    for `pnfs_waste.sh` against a real workload, which is still the way to
    tell whether a given deployment's access pattern actually benefits.

40. **A kernel-side fix that compiled, linked, and passed review three times
    over before anyone noticed it was never in the kernel being tested.**
    `dev/mkpatch.sh`'s file list is an explicit, hand-maintained array of
    exactly which files the generated patch covers - a deliberate choice,
    says its own comment, not an accident - and `fs/nfs/read.c` had never
    needed to be in it, because no prior change in this project's history
    touched a core NFS file outside the driver's own `bcachefs_layout.c` /
    `bcachefs_ds.c`. #39's fix does: the two new hook call sites
    (`pnfs_expand_readahead()`, `pnfs_expand_read_folio()`) live in
    `nfs_readahead()` and `nfs_read_folio()`, in `read.c` - and every build
    and every VM test ran, passed its *other* assertions, and silently
    tested a kernel with neither call site in it, because `mkpatch.sh`
    diffed the checkout against a file list that did not include the one
    file the actual fix lived in. Three full edit/rebuild/retest cycles
    produced the exact same `ds_read_wasted` ratio, bit for bit, before a
    debug counter placed *inside* the hook functions themselves - not in
    `read.c`, which would have had the same blind spot, but in the driver
    file that was correctly tracked - read back zero calls and made the gap
    obvious. `grep DBGPROBE nix/patches/*.patch` after a probe added to a
    *newly*-touched file, before spending another cycle on it, is the
    lesson: a clean build and a passing-elsewhere test prove the patch
    applies and the tree is consistent, never that a specific edit is in
    the patch at all.

41. **A stable update can add a mainline API an out-of-tree compat layer
    already provides.** Moving to nixpkgs 26.11 moved the kernel from 6.18.50
    to 6.18.66, and 6.18.66 backports `d8753f788ab4` ("fs: provide accessors
    for ->i_state", Stable-dep-of `8ee09f597763`) - accessors upstream
    expected to land in mainline 6.19, and the point bcachefs-tools'
    `fs/vfs/fs.h` gates its compat definitions on. On 6.18.66 the kernel
    defines `inode_state_read()`, `inode_state_read_once()` and
    `inode_state_set_raw()` too, so every module translation unit that
    included that header died with "redefinition of 'inode_state_read'" and
    the module did not build at all. The gate now names the backport
    (`KERNEL_VERSION(6,18,66)`), which also covers mainline 6.19 and later
    because those compare greater; naming the release an API is *expected* in
    is not the same as naming the release that carries it when a stable branch
    backports it first. The class of break - a compat definition a stable
    update suddenly duplicates - is worth checking for whenever the kernel
    base moves within a series, not only across a major version.

42. **[Superseded by 52: no such key is made now, and `bch2_folio_dirty_partial_blocks()` is deleted. The lesson - find the producer, not the consumers - is 52's.] An encoded write's key is not whole blocks, and writeback assumed every
    key is.** `bch2_write()` takes whole blocks only, and `__bch2_writepage()`
    builds its bios from maximal runs of sectors whose state is at least
    `SECTOR_dirty` - dirty, dirty-reserved and allocated - with no regard for
    block boundaries. Upstream gets away with that: an extent's keys are whole
    blocks, so the states `bch2_folio_set()` reads out of the btree change only
    on a block boundary, and `bch2_set_folio_dirty()` rounds what it dirties to
    blocks. This fork's encoded writes end a key where the request's data ends,
    *to the sector* (`bch2_encoded_write_unit()`; it cannot be a block - the
    rest of the block is bytes the peer did not send and cannot be trusted to
    have right, gotcha 33), so a block can be allocated for its first sectors
    and unallocated for the rest. At the end of a file a key ending in i_size's
    block always is. A run that takes in the allocated part of such a block
    ends mid-block, and the kernel refuses the bio:

    `bch2_write() misaligned write: bi_size 43520 block_size 4096`

    That was a 53-sector run - two dirty blocks, then 37 allocated sectors
    ending exactly at `i_size`, the rest of the block unallocated - and it was
    the first fsx seed of the bcachefs suite, deterministically, on Linux
    6.18.66 / bcachefs-tools v1.39.7. The same suite passed on 6.18.50 /
    v1.39.6 with the same fork code, and *why* the older base never produced
    such a run was not established (the fork's key geometry is the same on
    both; the state dump above is what the fix is built from). It is a latent
    bug in the fork's design either way, and the fix does not depend on the
    answer.

    Three fixes were tried before the right one, and each is the obvious one:

    - *Drop the blocks that are only allocated.* Allocated does not mean
      "already on disk": an overwrite of allocated data leaves the sector
      allocated (`folio_sector_dirty()` moves only unallocated -> dirty and
      reserved -> dirty_reserved), and the folio's dirty bit is all that says
      the page cache is newer. Dropping them made the `dirty server cache` test
      fail - the data service served the pre-write extent.
    - *Pad the run out to the block.* The padded sectors are not dirty, so
      their reservation is added to the op and left on the folio: counted
      twice. The suite's 64-writer arm turned that into `fsync: No space left
      on device`.
    - *Skip a block that is mixed and that no writer touched* (true: a touched
      block is dirty throughout). This one is dead code. `__bch2_writepage()`
      calls `bch2_get_folio_disk_reservation()` before it snapshots the
      states, and that tops up `replicas_reserved` on every sector that lacks
      replicas whatever its state, hole sectors and compressed sectors
      (`nr_replicas` 0) included - so a predicate that spares a block with no
      reservation on it spares almost nothing, and the run that was meant to be
      trimmed gets padded and written anyway, with the reservation counted
      twice. It was caught by reviewing the commit against that function; its
      suite run was stopped before it finished, so what a green run would have
      shown is not known - but a green run would have proved only that the
      bio was aligned, not that the fix did what its message said.

    The fix is to make the block whole before anything is reserved or snapshotted:
    `bch2_folio_dirty_partial_blocks()` marks the clean sectors of every partly
    written block dirty the way the dirtying path does, with the same `i_sectors`
    accounting, so `bch2_get_folio_disk_reservation()` reserves for them with the
    rest of the folio and the run builder sees whole blocks - unchanged upstream
    code. Their bytes are the file's zeros (a hole, or the folio past `i_size`,
    which writeback has already zeroed). Rewriting the block is also what
    `__bch2_truncate_folio()` relies on: it zeroes the tail of a partial block
    and depends on the allocated sectors being written to get that to disk.

43. **[Superseded by 52: no such key is made now; `as_is_only`/`unaligned` are deleted.] A mover that reaches an encoded key panics in the decode path.** The
    other consumer of "keys are whole blocks" is the move path (copygc,
    rebalance, evacuate, scrub: everything that writes with
    `BCH_WRITE_data_encoded` and not `BCH_WRITE_encoded_only`).
    `bch2_write_prep_encoded_data()` copies an encoded extent as it stands only
    when the key is its whole frame (gotcha 38 scoped the looser test to
    `encoded_only` on purpose, so trimmed keys are still recompacted), and
    otherwise decompresses it, which hands `bch2_write_extent()` a bio of
    `live_size` sectors - and that function `BUG()`s on a bio that is not whole
    blocks. A fork key's `live_size` is whatever the request's sectors were, so
    every file written through the data service whose size is not a multiple of
    the block size has one at its tail, and the first time a mover touches it
    the kernel oopses. The suites never move an extent, so it was never seen.
    A key whose live range is not whole blocks is now copied as it stands (what
    the serving path does for it) or refused with an error, never decoded.
    `nix build .#checks.x86_64-linux.encoded-move` exercises it: a file written
    through the data service with a tail that is not whole blocks, then
    `bcachefs device evacuate` on the device it is on. On the module without the
    fix the evacuation hangs and the server oopses (`kernel BUG at
    fs/bcachefs/data/write.c:1633`, `BUG_ON(output_available & (block_size -
    1))`); with it, it completes, the bytes and the key are unchanged, the moved
    key is still served through the data service, and fsck is clean.

44. **A clean auto-merge is not a correct merge when the fork's hunk is an early
    return.** v1.39.7 added `rbio->bio.bi_end_io = rbio->end_io` to
    `bch2_rbio_retry()`, a few lines *below* the fork's bail-out for encoded
    reads, because the EC-reconstruct punt reaches that function without having
    gone through `bch2_read_endio()`. The fork's hunk applied without a
    conflict and returns before that line, so on such a punt the completion ran
    a second endio pass over a buffer that was never filled. The check of the
    rebase that compared added and removed lines per file could not see it: the
    lines were identical; what changed was what stood between them and the
    code that needed them.

45. **An `xprtsec=tls` mount was offered the plaintext data service.** The
    layout declines whatever the data service cannot authenticate (anything
    but AUTH_UNIX, so `sec=krb5` behaves as ordinary NFS), but nothing
    declined a mount that asked for transport security: its metadata went over
    TLS and its file data over a plaintext side channel to the data service's
    own port. A LAYOUTGET that arrived over a TLS session is now declined the
    same way, so the mount's I/O stays on the TLS connection.
    `nix build .#checks.x86_64-linux.encoded-tls` covers it: a TLS mount and a
    plain control (on another machine, gotcha 48) with the same bytes through
    each. Against the kernel without the guard the TLS mount is handed a layout
    segment and two writes and four reads go to the plaintext service; with it
    nothing does. Certificates and `tlshd` are nixpkgs' own test's recipe, with
    `tlshd` run as root (its DynamicUser cannot read a 0600 key) and the client
    anonymous - a client that presents a certificate is a mutual session, which
    an `xprtsec=tls` export refuses.

46. **An encoded write did not reserve quota, and refused an overwrite for want of
    space it did not need.** Both are things `bch2_direct_write()` does and the
    encoded write did not. They were found by review of the update (the write
    unit had no quota reservation and returned ENOSPC for a pure overwrite) and
    confirmed by running a test against the module without the fix.

    *Quota.* The write accounted the sectors it added with
    `bch2_i_sectors_acct(..., NULL, ...)`. With no reservation that call still
    checks the limit, and past a hard limit `bch2_quota_acct()` refuses it
    *without charging* - and its caller drops the return. So a write past a hard
    quota succeeded, the file grew, and the owner's count did not: the file held
    6 MiB and the owner was charged 4 MiB of a 4 MiB limit. Freeing those sectors
    later is a count going negative, which `bch2_quota_check_limit()` BUG()s on;
    removing the file did exactly that, `kernel BUG at
    fs/bcachefs/fs/quota.c:238`, an oops on the server. Now the key's logical
    size is reserved up front, charged out of the reservation, and the rest put,
    as the direct write path does; a refusal still lets through a write over a
    range that is already allocated, since that adds no usage to refuse.

    *ENOSPC.* The up-front disk reservation was refused on a full filesystem even
    for a write over data the file already holds - and the application saw
    `No space left on device`. `bch2_extent_update()` already treats a write that
    does not increase usage as unable to fail for want of a reservation; only the
    up-front one refused it. `bch2_dio_write_check_allocated()` makes the
    exception for direct writes and `bch2_check_range_allocated()` (now not
    static) is the same check for this one, restricted to ENOSPC so that any other
    failure of the reservation still fails the write.

    Two things about testing it that are not obvious. A quota's hard limit does
    not bind a writer with `CAP_SYS_RESOURCE` (`ignore_hardlimit()`), and root has
    it: the first version of the test wrote as root and *passed on the unfixed
    module*, because nothing it did was ever refused. The writer has to be the
    quota's own user (`setpriv`, uid 4242 here), and the data service
    authenticates as the caller so that is the identity it sees. And the quota
    arithmetic is only visible if the test asks for it: `charged == what the file
    holds` is the assertion that catches a write that grew the file uncounted, and
    `charged == 0` after the file is removed is the one that catches the oops.
    `nix build .#checks.x86_64-linux.encoded-limits` runs it (a boot, not a
    build: it shares the bcachefs suite's kernel and module through
    `nix/tests/kernel-bed.nix`).

47. **A decline the client does not take as final stalls every I/O for minutes.**
    The layout driver declines a LAYOUTGET for reasons that do not change for the
    life of a mount - a mount that is not AUTH_UNIX, one over TLS, a filesystem
    whose unit the read path cannot carry - and answered
    `NFS4ERR_LAYOUTTRYLATER`, on the reading that it means "use the MDS for
    now". The Linux client reads it as a conflict with another client:
    `nfs4_layoutget_handle_exception()` says "we retry for a little while, and
    then eventually give up", and it does - it re-sends the LAYOUTGET with a
    growing delay and does no I/O in the meantime. Measured on a mount with
    `xprtsec=tls`: a 1 MiB write took 180 s and the read of it 376 s, the client
    sending a LAYOUTGET every 15-30 s and never a WRITE, where the same transfer
    through the data service took half a second. The `sec=krb5` decline had had
    that cost all along. Smaller transfers did not help (721 s to read with a
    64 KiB `rsize`): it is a timer, not a size. The right status is
    `NFS4ERR_LAYOUTUNAVAILABLE`, which the client documents as "we are not
    supposed to use pnfs on the file ... go inband": it falls back at once and
    asks again after its own window, and the block layout driver returns it for
    its own cannot-serve cases. The fork's three declines now do, and
    `encoded-tls` bounds the TLS mount's I/O (a driver-side deadline: the
    driver's one shell per machine blocks behind a process in a hard NFS wait,
    so an in-shell `timeout` never fires) and fails in 76 s, with the reason, on
    the old status. How it was found is the lesson: the TLS test passed, slowly, and a pass that takes ten
    minutes for one megabyte is a finding, not a pass.

48. **Two mounts of one server are one client, whatever the second asked for.**
    Found writing the TLS test, and it decides how such a test can be built.
    The Linux client keeps one `nfs_client` - one connection, one transport
    policy - per server, and a second mount joins it rather than making its own:
    a plain mount made after a TLS one came up as `xprtsec=tls`, and one made
    *before* it had the TLS mount refused by the export for arriving on a
    plaintext connection (`LOOKUP` -> `NFS4ERR_WRONGSEC`, then a mount error that
    says only "Operation not permitted"). Mounting through the server's other
    address does not help: NFSv4.1 trunking detection merges clients that report
    the same server identity. So a control that must be *plain* while another
    mount is *TLS* has to be a different machine. The same goes for any test of
    a per-mount property - sec flavour, transport security, an `nconnect` count -
    that mounts the same server twice from one client and trusts the second
    mount's `/proc/mounts` line (the shared mount reports the options it was
    asked for, not the ones in force).

49. **At a 512-byte block size the stored tail of a file written through the data
    service was wrong - ROOT-CAUSED AND FIXED (see the end of this entry); the "no layout below page-size blocks" mitigation is still in place.** Found setting up `encoded-move`.
    `bcachefs format` takes the block size from the device, and the small
    emulated devices these checks use (256-512 MiB) got **512**, where the
    suites' 4 GiB devices and a deployment's get 4096 - so the first version of
    the move test was exercising a configuration nothing else does, and had to
    pin `--block_size=4096` (as `encoded-limits` and `encoded-tls` now do). On
    that first version, a 1 MiB + 1000 byte file written through the layout read
    back with its tail wrong on **32 of 54 runs** (one and two devices, five
    shapes of write - a single write, two writes, an append, a write then `sync`,
    and a bare 1000-byte file; the one batch with a single device and the plain
    two-write shape stored it right 6 times out of 6, so it is not uniform) and on
    **0 of 18** at 4096: bytes either zero or random-looking, the same
    through the server's buffered read, its direct read and the client, so it is
    what is *stored*, not what one reader returns. Random-looking is the worrying
    part: it reads like uninitialised memory reaching the extent. The extent keys
    in one corrupt run were 512-byte (one-sector) keys with `c_size 1`, and the
    key for the tail was a 2-sector key; what the encoded write put in the
    sectors the request did not cover was not examined. Not investigated further,
    because no configuration this project targets formats at 512, but it is a
    data-integrity bug on a path that is reachable, and the failing run is easy
    to reproduce: `bcachefs format --block_size=512`, write 1 MiB + 1000 bytes
    through a pNFS mount, compare the last 1000 bytes.

    **Root cause (found while testing the block-granular change, gotcha 52).** Not the
    server, not key granularity: the *client's* `bc_write_unit_alloc()`. The codec and
    the transport address a unit's buffer by page, from offset 0 of its first page
    (`bc_ds_buffer_pages()` documents that the buffer must be page aligned), and the
    buffer for the last unit of a tail request was `kvzalloc(unit_len)` - at 512-byte
    blocks a 1000-byte tail is a 1024-byte frame, a slab object, which is not page
    aligned. The frame the client compressed was therefore built from the *rest of the
    page that slab object sat in*: other kernel objects, kernel pointers (`88 f3 3f ff`
    in the stored bytes), or zeros, depending on what the slab held - which is why it was
    intermittent, random-looking, the same through every reader (what is stored is
    wrong) and "not uniform" across shapes. The checksum covered the garbage, so
    nothing noticed. Only units *smaller than a page* have the problem, so it never
    showed at 4096 (every unit is at least a page). The shape tells: of the sizes
    tried, exactly those whose last unit is built in the pad buffer and is under a page
    failed (100, 513, 1000, 2000 bytes); 512, 1024, 1536 (encoded straight from the
    request's pages) and everything of a page or more passed. A raw read of the device
    at the key's pointer showed a zstd frame whose literals were kernel pointers.
    Fix: the buffer is allocated in whole pages, and `bc_ds_buffer_pages()` refuses a
    buffer that is not page aligned (WARN once, NULL, the range goes to the MDS) instead of
    trusting every caller. Measured with the mitigation bypassed
    (the adversarial pass: 19 shapes x 12 repeats x 2 modes, 512-byte blocks): **0 of 228 files
    wrong with the whole-page buffer, 54 of 228 with the old slab allocation.** (This entry
    used to say 59 of 70 before and 0 of 91 after, from a different and smaller set of runs;
    the two pairs do not compare, and the 228-run figure is the one that was repeated.) The mitigation is deliberately still in the tree -
    removing it is a release decision (it is one `if` in
    `bch2_encoded_extent_unit_max()` and the `encoded-limits` arm that checks it) - and
    the "cause unexplained" claims elsewhere were wrong in the other direction: the old
    front/back padding path had the same bug, so at 512 it was hit by every unaligned
    request, not only tails.

50. **The hand-kept patch file list failed a third time, and the test that caught
    it was written for something else.** `dev/mkpatch.sh` built the kernel patch
    from an explicit list of files "so that the patch's coverage is a decision
    and not an accident". It was wrong for `fs/nfs/read.c` (gotcha 40), for
    `fs/nfs/pnfs.c` (found in the 6.18.66 update), and now for `fs/nfsd/export.c`:
    the one-line call that makes nfsd refuse a pnfs export naming a GSS flavour was
    in the checkout, compiled when the tree was built, and was not in the
    generated patch - while the function it calls, in a listed file, was, so the
    symbol existed in the running kernel and nothing looked wrong. The only thing
    that noticed was a test that mounts such an export and expects it refused; a
    kprobe on the function showed it never ran. The list is gone. The patch is
    `git diff baseline` over the whole tree, and the script refuses to run with an
    untracked source file, the one thing a tree diff cannot see. The lesson is the
    one in 40, stated harder: a clean build and a green suite prove the patch
    applies and the tree is consistent, never that a given edit is in the patch;
    only a test that *exercises the edit* does.

51. **[The reconcile and as-is halves are superseded by 52 - every key is recompressible now. The userspace-agreement half stands in principle: the flake still builds the tools from the patched tree.] A key that cannot be recompressed must not be asked to be, and a move of it is a
    copy.** Gotcha 43 stopped the kernel panicking when a mover reached a key that is not
    whole blocks (every file written through the data service whose size is not a block
    multiple has one at its tail). Two further things were left, and a test of the
    *other* mover found both.

    *Reconcile hot loop.* After a `background_compression` change, reconcile queues every
    key whose codec differs from the wanted one. For the tail key that work cannot be
    done - the write path refuses to decode it - and reconcile does not recognise the
    error: `do_reconcile_extent()` logs it once, "skip it and continue", and leaves the
    key in its work list, so the scan picks it up again at once. Measured:
    `data_update_fail` climbing by about 3.4 million a second, the reconcile thread never
    idle, and `reconcile status` showing 1 KiB of compression work pending for good. The
    fix is not to ask: the two existing exemptions in `trigger.c` (unwritten and
    incompressible data have nothing to recompress) get a third, `!bch2_bkey_live_whole_blocks()`,
    and the evaluator in `work.c` follows the same helper.

    *A move is a copy.* The "copy as it stands" gate in `bch2_write_prep_encoded_data()`
    also required the key's codec to match the one now wanted. For an unaligned key that
    cannot be fixed by recompressing, so the mismatch just made the move fail: after a
    compression change, `bcachefs device evacuate` hung on the tail key. An unaligned
    key is copied as it stands whatever codec is wanted.

    *The userspace has to agree.* The reconcile predicate is shared between the module and
    the tools, and the fork changed it, so the **stock** `bcachefs fsck` computes the old
    answer and reports the module's (correct) entry as `extent_io_opts_not_set`. The test
    VMs had stock tools, and the final fsck of `encoded-move` was the thing that said so.
    The flake now builds the tools from the patched tree (`packages.bcachefs-tools`, and
    the tests and the NixOS module use it). Carrying upstream's `adef3bf68` (the nixpkgs
    patch for linux-headers 7.3) in the fork is what lets nixpkgs' own build apply to our
    source: it touches the same line as the `i_state` gate in gotcha 41.

    `encoded-move` covers all three: the whole-block file is recompressed, the tail key is
    left alone, the pending work drains and the failure counter stays flat, and the
    evacuation then completes.


52. **The producer of the odd key, not its consumers, was the bug: every key the data
    service makes is now a whole number of blocks.** Gotchas 42, 43 and 51 are one
    root: `bch2_encoded_write_unit()` ended an extent key at the request's last
    512-byte *sector* and began it at the request's first sector (`crc.offset` in
    sectors), with the frame padded to a block. Upstream bcachefs only ever makes keys
    that are whole blocks, so each consumer that relies on it was a separate bug, found
    one at a time by a failing test: writeback's run builder (`bch2_folio_dirty_partial_blocks()`),
    the mover's decode path (`BUG_ON` in `bch2_write_extent()`, then `as_is_only`), the
    loosened as-is gate (and `init_append_extent()`'s `live_size ?:`), reconcile's hot loop
    (`bch2_bkey_live_whole_blocks()`) and the evacuation hang (the `unaligned ||` codec
    clause). A fourth, found while changing it: a client whose idea of the file's size
    is stale wrote its sector padding over another writer's bytes - on the old code the
    new `encoded-move` loses 1000 bytes of the other writer's data (zeros where they were)
    and the service accepts it.

    **The invariant, and where each side enforces it.** A unit is one key that *is* the
    frame, and the frame is the request rounded up to a block:
    `req_offset` on a block, `desc.unit_offset == req_offset`, `desc.unit_len == round_up(req_len, block)`,
    so `crc.offset == 0` and `crc.live_size == crc.uncompressed_size`, both block multiples.
    A request that ends inside a block makes a key that reaches to the block's end - up to
    `block - 1` bytes past `i_size`, as upstream's own last block does - with zeros in it,
    and is stored only if `req_end >= max(bi_size, i_size)`. The rule is stated once, in
    `linux/encoded_extent.h` (`encoded_extent_write_shape_valid()`, `encoded_extent_write_tail_ok()`).

    - Server, bcachefs: `bch2_encoded_write_unit()` (`fs/encoded_extent.c`) - the shape check
      first, the tail check after the inode is read; the as-is gate in `bch2_write_prep_encoded_data()`
      is upstream's `live_size == uncompressed_size` again and is the backstop (a payload of
      any other shape is refused with `data_write_encoded_not_whole_extent`, never decoded:
      `BCH_WRITE_encoded_only` is kept for exactly this). btrfs: `btrfs_encoded_extent_write()`.
    - Client: `bc_write_pagelist()` declines a request that does not start on a block
      (`write_declined_start`) or ends inside one short of its own `i_size`
      (`write_declined_midfile`) to the MDS; `bc_write_step()` builds a unit from the request's
      own bytes only and zero-fills the last block of a tail request in a zeroed buffer.
      Units are cut at `unit_max` rounded down to a block.
    - What NFS does to a request matters: with a cached, uptodate page NFS *extends* a write to
      the whole page (`nfs_can_extend_write()`), and a partial write to a large folio reads it in
      first, so the request that reaches the layout is often aligned even when the application's
      write was not. Those are served from the client's own (uptodate) pages. The declines happen
      for a writer that has just opened a file whose pages are not cached.

    **The exclusion the tail check needs was not there.** The first version of this change read
    `bi_size`/`i_size` "under `bch2_pagecache_block()`", as the old comment on the write point
    claimed made two writes to one inode not overlap. It does not: the two-state lock is shared
    among every "block" taker (encoded writes, direct writes, truncate, fallocate) and excludes
    only the "add" side (the window between a buffered write's `write_begin` and `write_end`). So
    the encoded write now takes `i_rwsem`: shared for a request that ends on a block boundary
    (parallel with other units of the file; excludes buffered writes, truncate, fallocate, extending
    direct writes), exclusive for one that ends inside a block (nothing else may extend the file or
    overwrite the block between the check and the key). The order is `i_rwsem` then the pagecache lock,
    as truncate and the buffered path take them; the durability sync is after both are dropped.

    **Why the read side is safe.** A key may now end past `i_size`. The client clips to its `i_size`
    (`io->end = min(request end, i_size)`; a whole-unit direct decode only when the request covers
    the whole key), and the service's flush-before-read means a dirty folio is written back before
    a key is described. What a later extension sees past the old end of the file is whatever the
    block holds on disk: upstream's invariant is "bytes past EOF in the last block are zero on
    disk" (truncate-down rewrites the partial block through writeback; truncate-up
    `bch2_extend()` zeroes only the *cache* and relies on the disk). A key made by an encoded write
    has zeros there because the client put them in the frame - so the invariant holds, but it rests
    on the peer's word, which the service cannot check (`doc/security.md`). `encoded-move` truncates up
    after a tail write, truncates down into a key and back up, and writes sparsely beyond a tail, and
    reads the extension through the server (buffered and O_DIRECT) and the client.

    **What was deleted, and why unreachable** (bcachefs-tools commit messages carry the same):
    `bch2_folio_dirty_partial_blocks()` and its call (a block is never partly allocated);
    `as_is_only`, `unaligned` and the loosened as-is condition and `init_append_extent()`'s `live`
    (no key is partly a block; a payload that is not a whole key is refused); `bch2_bkey_live_whole_blocks()`
    and its two uses in reconcile (every key can be recompressed - `encoded-move` asserts it,
    with the failure counter flat, the work drained, and an evacuation that completes). Kept: the
    `encoded_only` flag and its refusal, the never-inline-an-encoded-write hook (a frame is not the file's
    bytes), the block-size < page-size "no layout" mitigation (gotcha 49: the wrong tail there was NOT the
    key granularity - at 512-byte blocks a sector is a block - but a client bug, found while testing
    this change and fixed; the mitigation stays until a release lifts it).

    **Residual risks.** (1) A filesystem written by an earlier build of this fork can hold sector-granular
    keys; with the compensations gone a mover or writeback reaching one hits upstream's `BUG_ON`s. There
    is no deployment of the fork yet; if there ever is one, such files must be rewritten (copy them) before
    the first mover runs. (2) The peer's zero-fill past the request's end is trusted. (3) A sub-block write
    in the middle of a file that NFS does not extend costs the MDS's read-modify-write. (4) Writes to
    different units of one file still run in parallel (shared `i_rwsem`); two writers of overlapping ranges
    remain last-writer-wins per unit, as for any two unlocked writers.

53. **[VERIFIED] The client's read path took `mapping.invalidate_lock` twice: a recursive read
    acquisition lockdep reports, and a deadlock when a writer queues between the two.** An
    adversarial pass ran fsx (mmap reads and writes) on two clients under a lock-validator kernel
    and got, on both, `WARNING: possible recursive locking detected`: `filemap_fault()` holds
    `mapping.invalidate_lock` (shared) across `->read_folio` (so do `filemap_create_folio()` and
    the contract in `Documentation/filesystems/locking.rst`: `read_folio` is called with
    `invalidate_lock` shared), `nfs_read_folio()` -> `bc_expand_read_folio()` ->
    `page_cache_ra_unbounded()`, which takes the same lock itself. An rwsem read lock taken twice
    by one task deadlocks as soon as a writer queues in between. **Whether any writer exists on an NFS
    client's mapping is the open question**: I searched this tree (`fs/nfs`, `mm/`, `fs/open.c`) and
    found none - `fs/nfs` never takes `invalidate_lock` exclusively, and the generic takers
    (`filemap_invalidate_inode()`, `secretmem`, `fallocate` for filesystems that opt in) are not on an
    NFS file's path. So this is [VERIFIED] a lockdep violation and a hazard that needs only the next
    writer (a client-side hole punch or clone, a later kernel, an out-of-tree module), and
    [SUSPECTED, not found] not a hang anyone can hit today. QA's suggestion of a punch racing a fault
    describes what the deadlock would look like, not a reachable path on this client. Nothing hung in
    any run: lockdep sees it on the first fault that gets there, which is the point of it.

    Reproduced first on the tree as it was (`encoded-lockdep` on the previous kernel: the
    report on both clients, at 18 s and 31 s of the workload, the stack above), then fixed, then
    the same check passing. The check is new: `nix/kernel.nix`'s `lockdep` variant (PROVE_LOCKING,
    DEBUG_ATOMIC_SLEEP, hung-task detection; a debug kernel nothing else boots, the shipped one
    byte-identical - `kernel-identity`), the bcachefs module rebuilt against it, fsx through mmap on
    two clients, a mmap reader of a file the server keeps punching holes in, a sequential mmap
    reader, and a dmesg grep on all three machines for lockdep reports, WARN, BUG, hung tasks,
    sleep in atomic context and the validator turning itself off. It first asserts that the
    validator is on, since an empty dmesg from a kernel without it proves nothing.

    **The fix has two halves, in two commits.** First the folio hook is dropped from `->read_folio`
    (the `->expand_read_folio` op, `pnfs_expand_read_folio()`, its call in `nfs_read_folio()`, which is
    stock again). That is the minimal safe change and it is what QA suggested - and on its own it
    costs random mmap reads dearly (below). Then what the hook was *for* is done where the lock is
    free: **`nfs_vm_fault()`** (`fs/nfs/file.c`, `CONFIG_NFS_V4_1` only; without it `.fault` is still
    `filemap_fault`) calls a new optional layout-driver op, `->expand_fault` (`pnfs_expand_fault()`,
    `pnfs.h`; NULL is one test), and then `filemap_fault()`. `bc_expand_fault()`
    (`fs/nfs/bcachefs_layout.c`) widens only a first-try *read* fault (not WRITE/MKWRITE, not a retry, not
    RETRY_NOWAIT) on a page that is not in the cache and that mm's own read-around is not going to
    serve (`bc_mm_reads_around()` is `do_sync_mmap_readahead()`'s test: VM_RAND_READ, no ra_pages,
    VM_SEQ_READ, `MMAP_LOTSAMISS`), so sequential mmap and everything mm handles run exactly as
    before. The window is the layout's unit around the faulting index, clamped to i_size, started with
    `page_cache_ra_unbounded()` - which takes `invalidate_lock` once, because the fault handler runs
    before `filemap_fault()` does. Like mm's own read-around it starts the I/O without the fault lock:
    when the fault may retry it drops the lock (`release_fault_lock()`), starts the fetch and returns
    `VM_FAULT_RETRY`; the retry finds the page in the cache and goes straight to `filemap_fault()`. No
    core mm is touched. `rf_calls`/`rf_expanded` are back.

    **What the hook was worth, measured** (a scratch bench: a 64 MiB file read cold through the layout,
    three repeats of each shape, identical every repeat; "removed" is the first half alone):

    | shape | read-folio hook | hook removed | fault handler (shipped) |
    |---|---|---|---|
    | sequential mmap (with and without MADV_SEQUENTIAL), `dd` 1 MiB, 64 KiB-stride mmap | 256-257 service reads, waste 0.145-0.148, `rf_calls` 0 | the same | the same (257 / 0.148, 256 / 0.145) |
    | random 4 KiB mmap reads (fio, 20 s) | 763 service reads, waste 2.04 | 16384 reads, **waste 60.8** | **258 reads, waste 0.152** |
    | random 16 KiB mmap reads (4000 I/Os) | 756 reads, waste 2.02, 0.85-2.3 s | 16000 reads, waste 60.7, 13.1-13.6 s | 258 reads, waste 0.152, 0.70-0.84 s |

    The sequential shapes never reached the hook (`rf_calls` 0 on every one, the suites' mmap arm too: gotcha
    39's "waste under 4% for the mmap arm" was the readahead expansion and the unit-aligned request, not
    this), and still do not. The random shapes are what it was for: mm gives a mapping that misses more
    than it hits no read-around (`MMAP_LOTSAMISS`), every fault arrives as one page, and each page cost a
    whole unit at the service. The fault handler is better than the hook was - each unit is fetched once
    (258 reads for 256 units, against about three per unit). [SUSPECTED, not tested: the hook ran with the
    faulting folio already in the cache and locked, so `page_cache_ra_unbounded()` fetched around it in
    pieces, where the handler runs first and fetches the unit whole.] Random `pread(2)` was never affected (it reaches
    `->readahead`).

    **The tests, both ways.** `encoded-lockdep` passes 6 of 6 on the final shape (3 without and 3 with the
    assertion that `rf_expanded` moved, 32 fault-path expansions in each run, so the validator saw the new
    code run), and fails 4 of 4 with the old hook put back in `->read_folio` beside the new one (a scratch
    patch, nothing committed): `possible recursive locking detected` through `bc_expand_read_folio()`,
    `nfs_read_folio()`, `filemap_fault()`. It fails 3 of 3 on the original tree. The amplification is
    asserted in `bcachefs` (a normal-kernel suite, since the lockdep kernel is slow): 16384 random 4 KiB mmap
    faults over a cold 64 MiB file must cost fewer than 4000 service reads and a waste ratio under 5, and
    `rf_expanded` must move. On the tree with the hook deleted it fails (16384 service reads, waste ratio
    63.0); with the fault handler it passes (258 reads, ratio 0.008, `rf_expanded` +256).

54. **[VERIFIED] The btrfs control backend described the whole stored frame as the live range,
    so a client decoded OLD bytes after a mid-file overwrite, a truncate or an append.** Pre-existing
    (it fails identically on the patches before the block-granular change). `btrfs_encoded_extent_read()`
    answered `unit_len = args.unencoded_len` - the extent's whole plaintext as it was written - with
    `plain_offset = 0`, as though every byte of the frame were live. A later write into the middle of an
    extent trims the extent *map* and leaves the frame, so for the overwritten range the peer took the
    frame's old bytes as the file's while the server (reading through btrfs) returned the new ones; after
    a truncate down and up it took bytes the file had lost; after an append onto a tail it took the tail's
    zeros. The descriptor's contract (`include/linux/encoded_extent.h`, and what the bcachefs backend does)
    is the live range and where it starts inside the frame. btrfs's own read already computes exactly that:
    the request offset, `args.len` (the mapped extent's end, clipped to i_size) and
    `args.unencoded_offset`. The fix is those three, for READ and for PROBE (extent map start/len/offset).

    The control suite had none of these shapes (whole units written once). `nix/tests/btrfs.nix` now
    checks 17 files - tails of 1, 100, 4095, 4097 and MiB+1000 bytes, a block overwritten in the middle
    of an extent by each of the layout, the MDS and the server, longer files overwritten in several
    places, truncate up after a tail, truncate down and up, appends onto a tail - against a model through
    three readers (the server's own, the client through the layout, the client through an NFSv3 mount of
    the same export). On the previous patch (`eef3639`) it fails on mid-long, mid-ends, truncate down then
    up (the old bytes, `D`, where zeros are expected) and append (zeros where the appended bytes are);
    on `b665323`'s patch it fails the same shapes *and* every tail (a 1-byte file is 4096 bytes: that
    patch stored sector-granular frames, so the block-granular change fixed those). On the fix: see the
    run counts in the report. Two things the shapes taught: a single 4 KiB overwrite compresses to
    nothing, is stored uncompressed, is refused by the service and sends the whole request to the MDS - so
    the shape that exercises the descriptor needs an overwrite of two or more blocks, and the test says so;
    and a read through the layout of a file that has a hole in it goes to the MDS as a whole request.

55. **[VERIFIED] A forged WRITE to a filesystem that is not served could take the server's kernel
    down.** The READ procedure refused a filesystem whose `unit_max()` is 0 ("cannot be served"); the
    WRITE procedure did not. bcachefs formatted with `--encoded_extent_max` above what one bio holds
    (`BIO_MAX_VECS` pages, 1 MiB) has `unit_max()` 0 and is offered no layout, but a forged WRITE of a unit
    of up to 2 MiB with a frame of more than 1 MiB was stored: the filesystem's own writers never produce
    such an extent (`bch2_write_bio_alloc()` clamps to `BIO_MAX_VECS` pages) and its read path cannot read
    one, so the next read of that file - the server's, an MDS read, anyone's - hit `kernel BUG at
    block/bio.c:61` from `__bch2_read_extent()` -> `bio_alloc_bioset()` -> `bvec_alloc()`. This was
    suspected to be in the write path's bio allocation; it is not (the write allocates its vectors itself
    and is fine). Reproduced on the previous kernel with a forged frame of 1.1 MB for a 2 MiB unit on a
    2 GiB filesystem with 4 MiB buckets (a small device's buckets are smaller than the frame, which the
    write path refuses before it gets anywhere - the earlier attempts on a 256 MiB filesystem were all
    `-ENODATA`); the log of that run is the evidence. The fix is in the procedure, so every backend gets
    it: a filesystem with `unit_max() == 0` is refused with `-EINVAL`, as the read is, and a unit longer
    than `unit_max()` with `-ENODATA`. `encoded-limits` has the forged-request arm (a control write to a
    served filesystem is accepted; the same call at the unserved one, large and small, and a forged READ, are
    refused; the file is unchanged; no kernel complaint). A filesystem at 512-byte blocks has
    `unit_max() == 0` too, so a forged write there is refused now as well.

56. **The KMSAN check failed for two reasons that were not bugs, and the first hid the second.**
    A KMSAN VM has a quarter of its RAM: 2096984 pages, 1497105 of them reserved for
    shadow and origin metadata, on the 8 GiB client. The suite's client is deliberately a
    small box under memory pressure (`dirty_ratio` 60), so under KMSAN the arm that exists to
    produce that state produced `panic_on_oom` instead, and the driver reported a
    `BrokenPipe` - which looked like a test-harness failure, and was a kernel panic in the
    log 60 lines above. The KMSAN client is now four times the size. Second, 245 of the first
    run's 395 reports were `uninit-value in kfence_protect_page`, blamed on a `kfree()` in
    `bch2_encoded_extent_write`, because that is the busiest allocator on the server and so
    the likeliest to be sampled by KFENCE; their origin chains end in
    `native_set_pte <- kfence_unprotect` and never in our code - KMSAN does not track the
    shadow of the page-table bits KFENCE flips. The check's rule (fail on a report whose stack
    names this code) could not tell them from a real one. KFENCE is off in the KMSAN
    variant. With both changed: three nodes, 0 reports naming this code, no panic. What
    remains is stock: the BPF trampoline's `bcmp`, a virtio use-after-free report, and
    `bch2_alloc_sectors_req` reading the never-initialised `ei_last_dirtied` of a fresh inode
    (stock `bch2_writepages` after an NFS truncate stores it into the allocator's write point,
    which our encoded write then reads: its reports name our function but start in upstream's).
    The lesson is the usual one about a check that fails for a reason other than the one it
    exists to test: read the *first* failure, and when it is not about the thing under test,
    fix the bed before trusting what the check says about the code.

