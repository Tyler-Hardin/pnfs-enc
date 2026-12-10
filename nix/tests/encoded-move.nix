# Every key a write through the data service makes is a whole number of blocks,
# and what that makes true: the movers (recompression, evacuation), the read path
# past the end of the file, and the writes that cannot be keys.
#
# The data service used to end a key where the request's data ended, to the
# *sector*, and upstream bcachefs never has a key that is not whole blocks. Every
# consumer that assumes it had to be patched, one at a time, each found by a
# failing test (writeback's run builder, the mover's decode path, reconcile, the
# as-is gate: doc/gotchas.md 42, 43, 51). The producer was changed instead
# (doc/gotchas.md 52): the key is the frame, a whole number of blocks; a request
# that ends inside a block is stored only at or past the end of the file, with
# zeros in the rest of the block, and the client declines to the MDS whatever
# does not start on a block or ends inside one short of the end of the file.
#
# So this is an INVARIANT test. A battery of write shapes is run through the
# layout, each into its own file - whole units, a tail at EOF, an append after a
# partial block, an overwrite of the middle of a unit, an overwrite of the middle
# of a block, an unaligned start, an unaligned end in mid-file, a truncate up
# after a tail write, a truncate down and up, a sparse write beyond a tail,
# overwriting and extending a tail in place, and an extension of the file by a
# second writer that the writing client has not heard about. For every file:
#
#  - the bytes are the model's, read through the server (page cache dropped, and
#    O_DIRECT, which is what is on the device) and through the client, cold;
#  - every extent key of the inode is a whole number of blocks, at both ends, and
#    its frame is (the dump of the extents btree), and the inode's i_blocks too;
#  - the write went the way it should - the data service for a shape that is a
#    key, the MDS for one that is not - by the client's counters, which also say
#    *why* it did not (write_declined_start / write_declined_midfile) and when the
#    *service* refused what the client had thought fine (ds_write_not_encoded).
#
# A shape that fails does not stop the others; the failures are collected and
# asserted at the end, so a run against a broken module says which shapes broke.
#
# Two writers whose requests end inside the SAME block are raced (dsrace, forged
# requests from two connections, a hundred files): the key each makes reaches to the
# block's end with zeros, so the one that lands last would replace the other's bytes
# with zeros unless the service serialises them. That is the exclusive i_rwsem a
# request ending mid-block takes (bch2_encoded_extent_write()); with no lock, or with
# the shared one every other request takes, the loser's data is replaced by zeros
# while both writers are told they succeeded.
#
# Two properties that are documented rather than fixed (doc/security.md) are asserted
# as documented, so that the document and the service cannot drift apart: the data
# service sends a stored frame whole, so a reader of the file can decode from it the
# bytes that a later overwrite or truncate took out of the file; and a peer that
# lies about the zeros past the end of a request makes its own bytes appear in its
# own file when the file is later extended.
#
# It then keeps what this file was always for: every key is recompressed (the tail
# key too: it is whole blocks now, so it can be decoded and written back, and it
# used to be the one reconcile could not touch), the pending work drains, the
# failure counter stays flat, `bcachefs device evacuate` completes and moves every
# key, the bytes and the keys survive, and an offline fsck is clean.
#
#   nix build .#checks.x86_64-linux.encoded-move -L

{ pkgs, lib, src ? ../../bcachefs-tools }:

let
  kernelBed = import ./kernel-bed.nix { inherit pkgs lib src; };
  inherit (kernelBed) linuxPackages bcachefsModule bcachefsTools;

  # A forged-WRITE client for the data service (see dswrite.c).
  dswrite = pkgs.stdenv.mkDerivation {
    name = "dswrite";
    dontUnpack = true;
    buildPhase = ''
      $CC -O2 -Wall -o dswrite ${../dswrite.c} \
        -I${pkgs.libtirpc.dev}/include/tirpc \
        -L${pkgs.libtirpc}/lib -Wl,-rpath,${pkgs.libtirpc}/lib -ltirpc
    '';
    installPhase = ''
      install -Dm755 dswrite $out/bin/dswrite
    '';
  };

  # The forger that can also send a READ and keep the payload (see fixtures/dsforge.c).
  dsforge = import ./fixtures/dsforge.nix { inherit pkgs; };

  # Two WRITEs to one file at the same moment, many files (see dsrace.c).
  dsrace = pkgs.stdenv.mkDerivation {
    name = "dsrace";
    dontUnpack = true;
    buildPhase = ''
      $CC -O2 -Wall -pthread -o dsrace ${../dsrace.c} \
        -I${pkgs.libtirpc.dev}/include/tirpc \
        -L${pkgs.libtirpc}/lib -Wl,-rpath,${pkgs.libtirpc}/lib -ltirpc
    '';
    installPhase = ''
      install -Dm755 dsrace $out/bin/dsrace
    '';
  };

  common = { ... }: {
    imports = [ ./emulation.nix ];

    boot.kernelPackages = linuxPackages;
    boot.extraModulePackages = [ bcachefsModule ];

    environment.systemPackages = [ pkgs.nfs-utils bcachefsTools dswrite dsrace dsforge pkgs.zstd ];
    networking.firewall.enable = false;

    virtualisation.cores = 4;
    virtualisation.memorySize = 4096;
  };
in
pkgs.testers.nixosTest {
  name = "pnfs-bcachefs-encoded-move";
  globalTimeout = 1800;

  nodes = {
    server = { ... }: {
      imports = [ common ];
      boot.kernelModules = [ "bcachefs" ];

      systemd.tmpfiles.rules = [ "d /srv/export 0777 root root -" ];

      # Two devices: the one the data is written to, and the one it is moved to.
      virtualisation.testEmulation.disks = {
        mv-a = { size = 256; };
        mv-b = { size = 256; };
      };

      services.nfs.server.enable = true;
      services.nfs.server.exports = ''
        /srv/export *(rw,fsid=0,insecure,no_subtree_check,crossmnt,pnfs,no_root_squash)
        /srv/export/mv *(rw,fsid=1,insecure,no_subtree_check,pnfs,no_root_squash)
      '';
    };

    client = { ... }: {
      imports = [ common ];
    };
  };

  testScript = ''
    import hashlib, base64, re, struct

    MV = "/srv/export/mv"
    CM = "/mnt/mv"
    B = 4096
    BS = B // 512          # sectors per block
    U = 262144             # encoded_extent_max, the unit ceiling
    MIB = 1048576

    CN = ["ds_write_ok", "ds_write_not_encoded", "ds_write_err", "write_declined",
          "write_declined_start", "write_declined_midfile", "write_declined_align"]

    def ccount(name):
        # Tolerant on purpose: on a kernel that predates a counter the answer is
        # 0, so the assertions that use it fail on what they are about rather
        # than on a missing file.
        rc, out = client.execute("cat /sys/kernel/debug/pnfs_bcachefs/%s 2>/dev/null" % name)
        return int(out.strip(), 0) if rc == 0 and out.strip() else 0

    def snap():
        return {n: ccount(n) for n in CN}

    def counter(name):
        return int(client.succeed("cat /sys/kernel/debug/pnfs_bcachefs/%s" % name))

    def ds_counter(name):
        rc, out = server.execute("cat /sys/kernel/debug/encoded_ds/%s" % name)
        return int(out) if rc == 0 else 0

    def blocks(path):
        """i_blocks, in 512-byte sectors."""
        return int(server.succeed("stat -c %%b %s" % path).strip())

    def sha(cmd):
        return server.succeed("(%s) | sha256sum" % cmd).split()[0]

    def no_kernel_complaints(why):
        out = server.succeed(
            "dmesg | grep -E 'kernel BUG|BUG:|WARNING: CPU|Oops|misaligned write' || true").strip()
        assert not out, "%s: the server's kernel complained:\n%s" % (why, out[:800])

    def usage():
        return server.succeed("bcachefs fs usage -h %s 2>&1" % MV)

    failures = []

    def fail(shape, msg):
        failures.append("%s: %s" % (shape, msg))
        server.log("FAIL %s: %s" % (shape, msg))

    start_all()
    client.wait_until_succeeds("ping -c1 -w1 server", timeout=120)

    # --- a two-device filesystem whose data all goes to the first -----------------
    # Both targets name `src`, so nothing is moved on its own account: the one move
    # in this test is the one asked for. --block_size is pinned: bcachefs format
    # takes it from the device, and a small device gets 512-byte blocks, which the
    # data service is not offered for (doc/gotchas.md 49).
    server.succeed(
        "bcachefs format --force --block_size=4096 --replicas=1 --compression=zstd "
        "--background_compression=zstd "
        "--label=src /dev/mapper/mv-a --label=dst /dev/mapper/mv-b "
        "--foreground_target=src --background_target=src")
    server.succeed("mkdir -p %s" % MV)
    server.succeed("mount -t bcachefs /dev/mapper/mv-a:/dev/mapper/mv-b %s" % MV)
    server.succeed("chmod 0777 %s" % MV)
    server.succeed("systemctl restart nfs-server.service")
    server.wait_for_unit("nfs-server.service")

    client.succeed("mkdir -p /mnt")
    # actimeo is long on purpose: the stale-client shape needs a client whose
    # idea of the file's size is not refreshed behind its back.
    client.wait_until_succeeds(
        "mount -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy,actimeo=3600 server:/ /mnt",
        timeout=120)
    for m in (server, client):
        m.succeed("mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug")
    client.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")
    uuid = server.succeed("ls /sys/fs/bcachefs | grep -E '^[0-9a-f-]{36}$' | head -1").strip()

    # --- the model: what every file is supposed to hold --------------------------
    model = {}

    def put(name, off, n, ch, cold=False):
        """Write n bytes of ch at off through the client, flushed. Returns the
        client's counter deltas, so the caller can say which way it went.

        cold: drop the client's page cache first. NFS extends a write to the whole
        page when the page is cached and uptodate (nfs_can_extend_write), so a
        sub-page write is only a sub-page *request* when the page is not cached -
        which is what a writer that has just opened the file has."""
        if cold:
            client.succeed("echo 3 > /proc/sys/vm/drop_caches")
        before, w0 = snap(), ds_counter("write")
        client.succeed(
            "head -c %d /dev/zero | tr '\\000' '%s' | "
            "dd of=%s/%s bs=%d seek=%d oflag=seek_bytes iflag=fullblock "
            "conv=notrunc,fsync status=none" % (n, ch, CM, name, n, off))
        after, w1 = snap(), ds_counter("write")
        m = model.setdefault(name, bytearray())
        if len(m) < off:
            m.extend(b"\0" * (off - len(m)))
        m[off:off + n] = ch.encode() * n
        d = {k: after[k] - before[k] for k in CN}
        d["service_writes"] = w1 - w0
        server.log("put %s [%d,%d) %r: %s (last request seen by the layout: offset %d, count %d; "
                   "client i_size %s)" % (name, off, off + n, ch, d, ccount("ds_last_write_off"),
                                          ccount("ds_last_write_len"),
                                          client.succeed("stat -c %%s %s/%s" % (CM, name)).strip()))
        return d

    def trunc(name, size):
        client.succeed("truncate -s %d %s/%s && sync" % (size, CM, name))
        m = model.setdefault(name, bytearray())
        if size < len(m):
            del m[size:]
        else:
            m.extend(b"\0" * (size - len(m)))

    # --- the invariant -----------------------------------------------------------
    def dump_keys(name):
        ino = int(server.succeed("stat -c %%i %s/%s" % (MV, name)).strip())
        txt = server.succeed("cat /sys/kernel/debug/bcachefs/%s/btrees/extents/keys" % uuid)
        keys = []
        crcs = None
        for line in txt.splitlines():
            m = re.search(r'type (\w+) (\d+):(\d+):\S+ len (\d+)', line)
            if m:
                crcs = None
                if int(m.group(2)) == ino:
                    end, size = int(m.group(3)), int(m.group(4))
                    crcs = []
                    keys.append({"type": m.group(1), "start": end - size, "end": end,
                                 "len": size, "crc": crcs, "line": line.strip()})
                continue
            if crcs is not None:
                for c in re.finditer(r'c_size (\d+) size (\d+) offset (\d+) .*?compress (\w+)', line):
                    crcs.append({"c_size": int(c.group(1)), "size": int(c.group(2)),
                                 "offset": int(c.group(3)), "compress": c.group(4)})
        return keys

    def check_keys(name):
        """Every key of the inode is a whole number of blocks, at both ends, and so
        is the frame it points into."""
        keys = dump_keys(name)
        bad = []
        for k in keys:
            if k["start"] % BS or k["end"] % BS or k["len"] % BS or not k["len"]:
                bad.append("key not whole blocks: " + k["line"])
            for c in k["crc"]:
                if c["size"] % BS or c["offset"] % BS:
                    bad.append("frame not whole blocks (size %d offset %d): %s" % (
                        c["size"], c["offset"], k["line"]))
        b = blocks("%s/%s" % (MV, name))
        if b % BS:
            bad.append("i_blocks %d is not a whole number of blocks" % b)
        return keys, bad

    def server_sha(name, direct=False):
        if direct:
            return server.succeed(
                "dd if=%s/%s bs=65536 iflag=direct status=none | sha256sum" % (MV, name)).split()[0]
        server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
        return server.succeed("sha256sum %s/%s" % (MV, name)).split()[0]

    def first_diff(name):
        """Where the server's file first differs from the model, for the failure
        message only: read in pieces, so no single reply is large."""
        want = bytes(model[name])
        step = 32768
        for off in range(0, max(len(want), 1), step):
            got = base64.b64decode(server.succeed(
                "dd if=%s/%s bs=%d skip=%d count=1 status=none | base64 -w0" % (MV, name, step, off // step)))
            exp = want[off:off + step]
            if got != exp:
                i = next((j for j in range(min(len(got), len(exp))) if got[j] != exp[j]),
                         min(len(got), len(exp)))
                return "first at %d (got %r want %r)" % (off + i, got[i:i + 16], exp[i:i + 16])
        return "no difference found on a re-read"

    def check_file(shape, name):
        """The bytes, through every reader; then the keys."""
        want = bytes(model[name])
        digest = hashlib.sha256(want).hexdigest()
        size_s = int(server.succeed("stat -c %%s %s/%s" % (MV, name)).strip())
        if size_s != len(want):
            fail(shape, "%s: the server says %d bytes, want %d" % (name, size_s, len(want)))
        if server_sha(name) != digest:
            fail(shape, "%s: the server's buffered read differs from the model, %s" % (
                name, first_diff(name)))
        # what is on the device: O_DIRECT, so not the page cache
        if server_sha(name, direct=True) != digest:
            fail(shape, "%s: the server's O_DIRECT read (what is stored) differs from the "
                 "model, %s" % (name, first_diff(name)))
        client.succeed("echo 3 > /proc/sys/vm/drop_caches")
        cs = int(client.succeed("stat -c %%s %s/%s" % (CM, name)).strip())
        if cs != len(want):
            fail(shape, "%s: the client says %d bytes, want %d" % (name, cs, len(want)))
        cgot = client.succeed("sha256sum %s/%s" % (CM, name)).split()[0]
        if cgot != digest:
            fail(shape, "%s: the client (decoding what the service sends) differs from the "
                 "model" % name)
        keys, bad = check_keys(name)
        server.log("%s keys (start, len, codecs): %s" % (name, [(k["start"], k["len"], [c["compress"] for c in k["crc"]]) for k in keys]))
        for b in bad:
            fail(shape, "%s: %s" % (name, b))
        return keys

    def route(shape, d, want):
        """want: 'ds' (served by the data service), 'start' / 'midfile' (declined
        by the client for that reason), 'refused' (the client sent it and the
        service refused: -ENODATA, so it went to the MDS)."""
        ok = True
        if want == "any":
            server.log("%s: route unconstrained: %s" % (shape, d))
        if want == "ds":
            ok = (d["ds_write_ok"] >= 1 and d["service_writes"] >= 1 and
                  d["ds_write_not_encoded"] == 0 and d["ds_write_err"] == 0 and
                  d["write_declined"] == 0)
        elif want == "start":
            ok = (d["write_declined_start"] >= 1 and d["ds_write_ok"] == 0 and
                  d["service_writes"] == 0)
        elif want == "midfile":
            ok = (d["write_declined_midfile"] >= 1 and d["ds_write_ok"] == 0 and
                  d["service_writes"] == 0)
        elif want == "refused":
            ok = (d["ds_write_not_encoded"] >= 1 and d["ds_write_ok"] == 0 and
                  d["write_declined"] == 0)
        if not ok:
            fail(shape, "a write that should have gone '%s' did not: %s" % (want, d))

    # --- the battery -------------------------------------------------------------
    # 1. whole units, aligned both ends
    f = "aligned.bin"
    route("aligned", put(f, 0, 2 * U, "A"), "ds")
    check_file("aligned", f)

    # 2. a tail at EOF: the size is not a block multiple
    f = "tail.bin"
    route("tail", put(f, 0, MIB + 1000, "T"), "ds")
    keys = check_file("tail", f)
    # the key that stores the tail covers the whole last block
    if keys and keys[-1]["end"] * 512 != ((MIB + 1000 + B - 1) // B) * B:
        fail("tail", "the last key ends at byte %d, want the end of the block %d" % (
            keys[-1]["end"] * 512, ((MIB + 1000 + B - 1) // B) * B))

    # 3. a small tail, a tail in the second block of a unit
    f = "tail-small.bin"
    route("tail-small", put(f, 0, 100, "y"), "ds")
    check_file("tail-small", f)
    f = "tail-5b.bin"
    route("tail-5b", put(f, 0, 5 * B + 17, "q"), "ds")
    check_file("tail-5b", f)
    f = "tail-3b.bin"
    route("tail-3b", put(f, 0, 3 * B + 17, "x"), "ds")
    check_file("tail-3b", f)

    # 4. an append after a partial block: starts inside the block, so the MDS
    f = "append.bin"
    route("append", put(f, 0, 10000, "a"), "ds")
    route("append", put(f, 10000, 20000, "b", cold=True), "start")
    check_file("append", f)

    # 5. an overwrite of the middle of a unit, on block boundaries: a key, and it
    # trims the key it lands in
    f = "mid-unit.bin"
    route("mid-unit", put(f, 0, 2 * U, "A"), "ds")
    route("mid-unit", put(f, B, 2 * B, "M"), "ds")
    check_file("mid-unit", f)

    # 6. an overwrite of the middle of a block: the MDS
    f = "mid-block.bin"
    route("mid-block", put(f, 0, 2 * U, "A"), "ds")
    route("mid-block", put(f, 100, 5000, "u", cold=True), "start")
    check_file("mid-block", f)

    # 7. an unaligned END in mid-file, whole start: the MDS, and why
    f = "end-midfile.bin"
    route("end-midfile", put(f, 0, 2 * U, "A"), "ds")
    route("end-midfile", put(f, 0, 5000, "e", cold=True), "midfile")
    # NFS rounds a partial write up to its (large) folio by reading it in, so
    # this one reaches the layout as a whole aligned request - correct, served by
    # the service, not asserted: only the bytes and the keys are.
    route("end-midfile", put(f, 2 * B, 5000, "f", cold=True), "any")
    check_file("end-midfile", f)

    # 7b. the same writes with the page CACHED: NFS extends the request to the whole
    # page (nfs_can_extend_write), so what reaches the layout is aligned and is
    # served by the data service from the client's own uptodate page. The route is
    # not asserted - it depends on the client - the bytes and the keys are.
    f = "extended.bin"
    route("extended", put(f, 0, 2 * U, "A"), "ds")
    route("extended", put(f, 100, 5000, "u"), "any")
    route("extended", put(f, 3 * B, 5000, "v"), "any")
    check_file("extended", f)
    f = "extended-tail.bin"
    route("extended-tail", put(f, 0, 10000, "a"), "ds")
    route("extended-tail", put(f, 10000, 3000, "b"), "any")
    check_file("extended-tail", f)

    # 8. a tail overwritten in place, and extended from inside its own block
    f = "tail-rewrite.bin"
    route("tail-rewrite", put(f, 0, 10000, "a"), "ds")
    route("tail-rewrite", put(f, 0, 10000, "b"), "ds")
    route("tail-rewrite", put(f, B, 10000 - B, "c"), "ds")
    check_file("tail-rewrite", f)
    f = "tail-extend.bin"
    route("tail-extend", put(f, 0, 5000, "a"), "ds")
    route("tail-extend", put(f, B, 3000, "b"), "ds")
    check_file("tail-extend", f)

    # 9. truncate UP after a tail write, and read the extension: zeros, from the
    # server (buffered and what is on the device) and from the client
    f = "trunc-up.bin"
    route("trunc-up", put(f, 0, 10000, "T"), "ds")
    trunc(f, 100000)
    check_file("trunc-up", f)
    # and again with nothing cached anywhere: the key's post-EOF bytes are the
    # file's bytes now
    server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
    trunc(f, 300000)
    check_file("trunc-up", f)

    # 10. truncate DOWN into the middle of an encoded key, then UP past where it
    # was: the bytes between must be zeros, not what the key held
    f = "trunc-down-up.bin"
    route("trunc-down-up", put(f, 0, 2 * U, "D"), "ds")
    trunc(f, U + 100)
    check_file("trunc-down-up", f)
    trunc(f, 2 * U + B)
    check_file("trunc-down-up", f)

    # 11. a sparse write beyond a tail: the gap is zeros. Aligned end, and a tail.
    f = "sparse.bin"
    route("sparse", put(f, 0, 10000, "T"), "ds")
    route("sparse", put(f, 40960, 2 * B, "S"), "ds")
    check_file("sparse", f)
    f = "sparse-tail.bin"
    route("sparse-tail", put(f, 0, 10000, "T"), "ds")
    route("sparse-tail", put(f, 40960, 5000, "s"), "ds")
    check_file("sparse-tail", f)

    # 12. the file is extended by another writer after this client last heard its
    # size. The client's own request is a perfectly good tail by its lights - it
    # ends where the file ended - and it is the SERVICE that has to refuse it,
    # because the data past the request in that block is the other writer's. A
    # service that stored it would write zeros over those bytes.
    # Delegations off for this file: a delegation recalled by the server's own
    # write would refresh the client's size and there would be nothing stale.
    server.succeed("sysctl -qw fs.leases-enable=0")
    f = "stale.bin"
    route("stale", put(f, 0, 10000, "a"), "ds")
    client.succeed("rm -f /tmp/ready /tmp/go /tmp/done")
    client.succeed(
        "sh -c '(exec 7<>%s/%s; touch /tmp/ready; "
        "while [ ! -e /tmp/go ]; do sleep 0.2; done; "
        "head -c 1808 /dev/zero | tr \"\\000\" N | "
        "dd bs=1808 seek=8192 oflag=seek_bytes iflag=fullblock conv=notrunc,fsync "
        "status=none >&7; echo $? > /tmp/done)' >/tmp/stale.log 2>&1 &" % (CM, f))
    client.wait_until_succeeds("test -e /tmp/ready", timeout=60)
    # The other writer: the server's own mount appends to the same block.
    server.succeed(
        "head -c 1000 /dev/zero | tr '\\000' B | "
        "dd of=%s/%s bs=1000 oflag=append conv=notrunc status=none" % (MV, f))
    before = snap()
    client.succeed("touch /tmp/go")
    client.wait_until_succeeds("test -e /tmp/done", timeout=120)
    after = snap()
    # the holder's descriptor closes as it exits; drop_caches below must find the
    # inode unused, or the client would keep the size it had
    d = {k: after[k] - before[k] for k in CN}
    server.log("stale: %s; client log: %s" % (d, client.succeed("cat /tmp/stale.log /tmp/done")))
    client.succeed("sleep 2")
    m = model[f]
    m.extend(b"B" * 1000)
    m[8192:10000] = b"N" * 1808
    route("stale", d, "refused")
    check_file("stale", f)
    server.succeed("sysctl -qw fs.leases-enable=1")

    no_kernel_complaints("after the battery")
    server.log("keys of every file:\n" + server.succeed(
        "grep -c . /sys/kernel/debug/bcachefs/%s/btrees/extents/keys" % uuid))

    # --- the service refuses what is not a key, whoever asks ----------------------
    # The client never sends these, so nothing above shows the SERVICE refusing
    # them. dswrite sends one WRITE of exactly the shape it is given, as AUTH_UNIX
    # root, to the open file's handle.
    def frame(plain_len, ch):
        client.succeed("head -c %d /dev/zero | tr '\\000' '%s' > /tmp/plain && "
                       "zstd -q -f -c /tmp/plain > /tmp/frame && base64 -w0 /tmp/frame > /tmp/frame.b64" %
                       (plain_len, ch))
        raw = base64.b64decode(client.succeed("cat /tmp/frame.b64"))
        pay = struct.pack("<I", len(raw)) + raw
        client.succeed("echo %s | base64 -d > /tmp/payload" % base64.b64encode(pay).decode())

    def forge(fh, req_off, req_len, unit_off, unit_len, plain_len, ch="F"):
        frame(plain_len, ch)
        out = client.succeed(
            "dswrite server 2050 %s %d %d %d %d 0 2 /tmp/payload" %
            (fh, req_off, req_len, unit_off, unit_len)).strip()
        mt = re.search(r'status=(-?\d+)', out)
        assert mt, "dswrite said: %s" % out
        return int(mt.group(1))

    f = "forge.bin"
    put(f, 0, 2 * B, "a")
    client.succeed("rm -f /tmp/fready /tmp/fgo")
    client.succeed("sh -c '(exec 7<>%s/%s; touch /tmp/fready; while [ ! -e /tmp/fgo ]; do sleep 0.2; done)' "
                   ">/dev/null 2>&1 &" % (CM, f))
    client.wait_until_succeeds("test -e /tmp/fready", timeout=60)
    fh = client.succeed("cat /sys/kernel/debug/pnfs_bcachefs/layout_fh").split("fh ")[-1].strip()
    server.log("forge: handle %s" % fh)
    ENODATA = -61
    # (what, req_off, req_len, unit_off, unit_len, plain_len)
    refusals = [
        ("frame starts before the request", B, B, 0, 2 * B, 2 * B),
        ("frame starts after the request", 0, 2 * B, B, 2 * B, 2 * B),
        ("request starts inside a block", 100, B - 100, 100, B, B),
        ("frame is a block longer than the request needs", 0, B, 0, 2 * B, 2 * B),
        ("frame is shorter than the request", 0, 2 * B, 0, B, B),
        ("zero-length request", 0, 0, 0, B, B),
        ("frame not a whole number of blocks", 0, B, 0, B + 512, B + 512),
        ("request ends inside a block with file data after it", 0, 5000, 0, 2 * B, 2 * B),
        ("wraps the offset space", (1 << 64) - B, 2 * B, (1 << 64) - B, 2 * B, 2 * B),
        ("past the largest file", (1 << 63) - B, 2 * B, (1 << 63) - B, 2 * B, 2 * B),
    ]
    sha0 = hashlib.sha256(bytes(model[f])).hexdigest()
    w0 = ds_counter("write")
    for what, ro, rl, uo, ul, pl in refusals:
        st = forge(fh, ro, rl, uo, ul, pl)
        server.log("forged write (%s): status %d" % (what, st))
        if st != ENODATA:
            fail("forged", "%s: status %d, want %d (-ENODATA, not served encoded)" % (what, st, ENODATA))
    if sha("cat %s/%s" % (MV, f)) != sha0 or int(server.succeed("stat -c %%s %s/%s" % (MV, f))) != 2 * B:
        fail("forged", "a refused write changed the file")
    keys, bad = check_keys(f)
    for b in bad:
        fail("forged", "after the refusals: " + b)
    # control: the same call with a valid shape is stored - an aligned overwrite,
    # and a tail at the end of the file. Without this the refusals above could be
    # a handle or a framing the service never accepts.
    st = forge(fh, 0, B, 0, B, B, "C")
    server.log("forged control (aligned overwrite): status %d" % st)
    if st != 0:
        fail("forged", "the control (a valid aligned write) was refused: status %d" % st)
    model[f][0:B] = b"C" * B
    st = forge(fh, 2 * B, 1000, 2 * B, B, B, "E")
    server.log("forged control (tail at EOF): status %d" % st)
    if st != 0:
        fail("forged", "the control (a valid tail at the end of the file) was refused: status %d" % st)
    model[f].extend(b"E" * 1000)
    client.succeed("touch /tmp/fgo; sleep 2")
    check_file("forged", f)

    # --- two writers into one block, at once ---------------------------------------
    # X writes 1000 bytes and Y writes 2904, both starting at the second block of a
    # one-block file, so each ends inside that block and each makes a whole-block key
    # holding its bytes and zeros. Whichever the service takes second must leave a
    # correct file: after Y the file is 7000 bytes of a's and Y's; after X then Y the
    # same, because Y's request covers X's. X after Y is a request that ends inside the
    # block short of the end of the file, which the service refuses (-ENODATA). So in
    # every serialisation Y is stored, X is stored or refused, and the bytes are
    # always the a's and then Y. Without the exclusion both pass the tail check against
    # the file as it was (4096 bytes), both are stored, and when X is stored last the
    # file is 7000 bytes with X's 1000 and then zeros - Y's bytes gone, and both writers
    # told they succeeded.
    RACE_N = 100
    RACE_DIR = "race"
    server.succeed("sysctl -qw fs.leases-enable=0")

    def race_payload(path, nbytes, ch):
        """A zstd frame, in bcachefs's framing, of one block: nbytes of ch, then zeros."""
        client.succeed("(head -c %d /dev/zero | tr '\\000' '%s'; head -c %d /dev/zero) > /tmp/rplain && "
                       "zstd -q -f -c /tmp/rplain > /tmp/rframe" % (nbytes, ch, B - nbytes))
        n = int(client.succeed("stat -c %s /tmp/rframe").strip())
        prefix = "".join("\\x%02x" % c for c in struct.pack("<I", n))
        client.succeed("(printf '%s'; cat /tmp/rframe) > %s" % (prefix, path))

    race_script = (
        "rm -f /tmp/fhs; mkdir -p CM/RACE_DIR; "
        "for i in $(seq 0 RACE_LAST); do n=$(printf %03d $i); "
        "head -c 4096 /dev/zero | tr '\\000' a | "
        "dd of=CM/RACE_DIR/r$n bs=4096 conv=fsync status=none; "
        "grep '^fh ' /sys/kernel/debug/pnfs_bcachefs/layout_fh | cut -d' ' -f2 >> /tmp/fhs; done"
    ).replace("CM", CM).replace("RACE_DIR", RACE_DIR).replace("RACE_LAST", str(RACE_N - 1))
    client.succeed(race_script)
    nfh = int(client.succeed("wc -l < /tmp/fhs").strip())
    assert nfh == RACE_N, "%d handles for %d files" % (nfh, RACE_N)
    race_payload("/tmp/px", 1000, "X")
    race_payload("/tmp/py", 2904, "Y")
    out = client.succeed("dsrace server 2050 /tmp/fhs "
                         "4096:1000:4096:4096:/tmp/px 4096:2904:4096:4096:/tmp/py")
    rst = [tuple(int(v) for v in l.split()[1:]) for l in out.strip().splitlines()]
    assert len(rst) == RACE_N, "dsrace reported %d of %d races" % (len(rst), RACE_N)
    from collections import Counter
    server.log("race statuses (X, Y): %s" % dict(Counter(rst)))
    want_race = hashlib.sha256(b"a" * 4096 + b"Y" * 2904).hexdigest()
    server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
    got = server.succeed(
        "cd %s/%s && for f in r*; do echo $f $(stat -c %%s $f) $(sha256sum < $f | cut -d' ' -f1); done"
        % (MV, RACE_DIR)).strip().splitlines()
    assert len(got) == RACE_N, "%d race files on the server" % len(got)
    lost = 0
    for i, (line, (sx, sy)) in enumerate(zip(sorted(got), rst)):
        name, size, digest = line.split()
        if sy != 0:
            fail("race", "%s: Y (the request that covers X's) was not stored: status %d" % (name, sy))
        if sx not in (0, ENODATA):
            fail("race", "%s: X got status %d, want stored or refused" % (name, sx))
        if int(size) != 7000 or digest != want_race:
            lost += 1
            if lost <= 5:
                fail("race", "%s (statuses X=%d Y=%d): size %s and the bytes are not 4096 a's and "
                     "2904 Y's - a stored write was replaced by the other's frame" % (name, sx, sy, size))
    if lost:
        fail("race", "%d of %d files lost a write that was reported stored" % (lost, RACE_N))
    server.log("race: %d of %d files wrong" % (lost, RACE_N))
    no_kernel_complaints("after the race")
    server.succeed("sysctl -qw fs.leases-enable=1")

    # --- two properties that are documented, not fixed (doc/security.md) ------------
    def last_fh():
        return client.succeed("grep '^fh ' /sys/kernel/debug/pnfs_bcachefs/layout_fh | cut -d' ' -f2").strip()

    def stored_frame_plain(fh, off, what):
        """What a peer can decode out of the payload the service sends for the key
        at OFF: the whole stored frame, whatever part of it the file still holds."""
        out = client.succeed("dsforge -f %s -o %d -l %d -O /tmp/held.payload server 2050 read" %
                             (fh, off, U)).strip()
        server.log("%s: READ at %d: %s" % (what, off, out))
        assert "status=0" in out, "%s: the service did not serve the READ: %s" % (what, out)
        # bcachefs's framing: a little-endian u32 length, then one zstd frame
        # (the payload is block-padded: the length says where the frame ends)
        client.succeed("n=$(od -An -tu4 -N4 /tmp/held.payload | tr -d ' '); "
                       "tail -c +5 /tmp/held.payload | head -c $n | zstd -d -q -c > /tmp/held.plain")
        return out

    def plain_runs(lo, hi, ch):
        """How many bytes of [lo, hi) of what was decoded are not CH."""
        return int(client.succeed("tail -c +%d /tmp/held.plain | head -c %d | tr -d '%s' | wc -c" %
                                  (lo + 1, hi - lo, ch)).strip())

    # (1) an overwrite: the second block of a two-block file is overwritten with R's
    # through the layout. The file holds R's there - the model, the server and the
    # client all say so below - and the service still sends the frame that holds the
    # A's: the key for the first block is the old frame with only its first block
    # live, and the frame cannot be trimmed.
    f = "redact.bin"
    route("redact", put(f, 0, 2 * B, "A"), "ds")
    route("redact", put(f, B, B, "R"), "ds")
    fhr = last_fh()
    check_file("redact", f)
    stored_frame_plain(fhr, 0, "overwrite")
    if plain_runs(B, 2 * B, "A") != 0:
        fail("held-frame", "after an overwrite of block 1 the payload for block 0 no longer "
             "decodes to the old bytes there: doc/security.md says it does and this is the "
             "documented property (if the service now trims or re-encodes, the document is "
             "what has to change)")

    # (2) a truncate: the second block is cut off; the key for the first keeps the
    # frame of both.
    f = "truncd.bin"
    route("truncd", put(f, 0, 2 * B, "T"), "ds")
    fht = last_fh()
    trunc(f, B)
    check_file("truncd", f)
    stored_frame_plain(fht, 0, "truncate")
    if plain_runs(B, 2 * B, "T") != 0:
        fail("held-frame", "after a truncate to one block the payload for block 0 no longer "
             "decodes to the old bytes of block 1: doc/security.md says it does")

    # (3) a peer that lies about the zeros. The frame says the whole block is Z's but
    # the request is 1000 bytes of it; the service cannot decode to check, stores it,
    # and when the file is extended past that point - without any write - the Z's
    # between the request's end and the block's are in the file.
    f = "liar.bin"
    put(f, 0, B, "a")
    fhl = last_fh()
    stl = forge(fhl, B, 1000, B, B, B, "Z")
    server.log("lying tail write: status %d" % stl)
    if stl != 0:
        fail("zero-fill-trust", "the service refused a tail whose frame is not zeros past the "
             "request (status %d): doc/security.md says it cannot tell" % stl)
    else:
        client.succeed("truncate -s %d %s/%s && sync" % (3 * B, CM, f))
        server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
        got = server.succeed("dd if=%s/%s bs=1 skip=%d count=%d status=none | tr -d '\\000' | wc -c" %
                             (MV, f, B + 1000, B - 1000)).strip()
        server.log("lying tail: %s non-zero bytes between the request's end and the block's end "
                   "after a truncate up" % got)
        if int(got) == 0:
            fail("zero-fill-trust", "the lie did not show up after the file was extended: "
                 "doc/security.md says it does")
        # and no further than the block: the next blocks are a hole
        beyond = server.succeed("dd if=%s/%s bs=%d skip=2 count=1 status=none | tr -d '\\000' | wc -c" %
                                (MV, f, B)).strip()
        if int(beyond) != 0:
            fail("zero-fill-trust", "bytes past the lying block are not zeros (%s non-zero)" % beyond)
    # the file is not what the model says (that is the point), so the movers below
    # and their checks leave it out
    model.pop(f, None)
    no_kernel_complaints("after the documented-property arms")

    if failures:
        server.log("FAILURES:\n" + "\n".join(failures))
    # Not asserted yet: the movers below are about the keys, and say so too.

    # --- a compression change: every key, the tail's too, is recompressed ---------
    # Reconcile queues every key whose codec differs from the one now wanted. A key
    # that is not whole blocks cannot be decoded and written back, and reconcile
    # used to be taught not to ask (doc/gotchas.md 51). There is no such key now:
    # the tail key is recompressed like every other, the work drains, and the
    # failure counter stays flat.
    def count(path):
        txt = server.succeed("cat /sys/fs/bcachefs/%s/counters/%s" % (uuid, path))
        word = txt.split("since mount:")[1].split()[0]
        mult = {"k": 1e3, "M": 1e6, "G": 1e9}.get(word[-1], 1)
        return float(word.rstrip("kMG")) * mult

    names = sorted(model)
    def all_codecs():
        out = {}
        for n in names:
            out[n] = [c["compress"] for k in dump_keys(n) for c in k["crc"]]
        return out

    before_codecs = all_codecs()
    server.log("codecs before the change: %s" % before_codecs)
    server.succeed("dmesg -C")
    for n in names:
        server.succeed("bcachefs set-file-option --background_compression=lz4 %s/%s" % (MV, n))
    server.succeed("echo 1 > /sys/fs/bcachefs/%s/internal/trigger_reconcile_wakeup" % uuid)

    def recompressed():
        return all("zstd" not in cs for cs in all_codecs().values())
    for _ in range(120):
        if recompressed():
            break
        server.execute("sleep 1")
    if not recompressed():
        server.log("reconcile status:\n" + server.execute("bcachefs reconcile status %s 2>&1" % MV)[1])
        server.log("dmesg: " + server.execute("dmesg | tail -15")[1])
    left = {n: cs for n, cs in all_codecs().items() if "zstd" in cs}
    if left:
        fail("recompress", "keys still zstd after the change (every key, the tail key too, "
             "should be recompressed): %s" % left)
    # tail.bin's last key is ONE block: lz4 cannot make it smaller, so reconcile
    # rewrites it as incompressible - that is the key having been processed, not
    # skipped (it used to stay zstd, because it could not be decoded at all). The
    # file whose tail key is several blocks shows the recompression itself.
    tail_codecs = all_codecs()["tail.bin"]
    if not tail_codecs or tail_codecs[-1] == "zstd":
        fail("recompress", "tail.bin's last key was left alone: %s" % tail_codecs)
    for n in ("tail-5b.bin", "tail-3b.bin"):
        if not all_codecs()[n] or any(c != "lz4" for c in all_codecs()[n]):
            fail("recompress", "%s: the key that holds the tail was not recompressed to lz4: %s" % (
                n, all_codecs()[n]))

    def pending():
        return server.succeed(
            "bcachefs reconcile status %s | awk '/compression:/{print $2}'" % MV).strip()
    for _ in range(60):
        if pending() == "0":
            break
        server.execute("sleep 1")
    server.log("reconcile status:\n" + server.succeed("bcachefs reconcile status %s" % MV))
    if pending() != "0":
        fail("recompress", "reconcile still has %s of compression work pending" % pending())
    f0, d0 = count("data_update_fail"), count("reconcile_data")
    server.execute("sleep 5")
    f1, d1 = count("data_update_fail"), count("reconcile_data")
    server.log("over 5 s: data_update_fail %+.0f, reconcile_data %+.0f" % (f1 - f0, d1 - d0))
    if f1 - f0 >= 1000 or d1 - d0 >= 10000:
        fail("recompress", "reconcile is spinning: data_update_fail +%.0f and reconcile_data "
             "+%.0f in five seconds" % (f1 - f0, d1 - d0))
    no_kernel_complaints("after the recompression")
    if "unhandled error from move_extent" in server.succeed("dmesg"):
        fail("recompress", "reconcile logged an unhandled error from move_extent")
    for n in names:
        check_file("recompressed", n)

    # --- the move ----------------------------------------------------------------
    rc, out = server.execute(
        "timeout 600 bcachefs device evacuate /dev/mapper/mv-a 2>&1 | tr '\\r' '\\n' | tail -6")
    server.log("evacuate: rc=%d\n%s" % (rc, out))
    no_kernel_complaints("after the move")
    if "Evacuation complete" not in out:
        fail("evacuate", "the evacuation did not complete:\n%s" % out)
    server.log("after the move:\n" + usage())
    for n in names:
        check_file("moved", n)

    # still served through the data service, from the cold cache
    r0, re0 = ds_counter("read"), counter("ds_read_err")
    client.succeed("echo 3 > /proc/sys/vm/drop_caches")
    for n in ("tail.bin", "aligned.bin", "trunc-up.bin"):
        got = client.succeed("sha256sum %s/%s" % (CM, n)).split()[0]
        if got != hashlib.sha256(bytes(model[n])).hexdigest():
            fail("moved", "%s read back wrong through the client after the move" % n)
    r1, re1 = ds_counter("read"), counter("ds_read_err")
    if not (r1 > r0 and re1 == re0):
        fail("moved", "reads after the move: service reads %d -> %d, errors %d -> %d" % (r0, r1, re0, re1))

    # the filesystem still takes a write, and it is a key
    w0 = ds_counter("write")
    client.succeed(
        "head -c 65536 /dev/zero | tr '\\000' 'N' | "
        "dd of=%s/after.bin bs=1M iflag=fullblock conv=fsync status=none" % CM)
    model["after.bin"] = bytearray(b"N" * 65536)
    if ds_counter("write") <= w0:
        fail("after", "the write after the move did not go through the data service")
    check_file("after", "after.bin")
    no_kernel_complaints("after a write following the move")

    # --- the filesystem's own books -----------------------------------------------
    # A clean shutdown and a boot, not a stopped nfsd. -n: look, do not repair.
    client.execute("umount -l /mnt")
    server.shutdown()
    server.start()
    for dev in ("mv-a", "mv-b"):
        server.wait_until_succeeds("test -e /dev/mapper/%s" % dev, timeout=180)
    rcF, outF = server.execute(
        "bcachefs fsck -n /dev/mapper/mv-a:/dev/mapper/mv-b 2>&1")
    server.log("fsck: rc=%d: %s" % (rcF, outF.strip()[-1500:]))
    if rcF != 0:
        fail("fsck", "fsck found the filesystem inconsistent (rc=%d): %s" % (rcF, outF.strip()[-600:]))

    assert not failures, "%d failure(s):\n%s" % (len(failures), "\n".join(failures))
  '';
}
