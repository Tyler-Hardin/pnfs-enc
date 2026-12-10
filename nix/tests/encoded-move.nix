# What a mover does with a key an encoded write made.
#
# The data service ends a key where the request's data ends, to the *sector*,
# and upstream bcachefs never has a key that is not whole blocks. Everything
# that moves an extent - copygc, rebalance, evacuate, scrub - reads it back and
# writes it again through the write path, and the write path's decode branch
# hands bch2_write_extent() a bio of live_size sectors, which BUG()s unless that
# is whole blocks. So a file written through the data service whose size is not a
# multiple of the block size has a key at its tail that panics the first mover to
# reach it. No other check here moves an extent, so nothing would have shown it.
#
# This one writes such a file, then moves it - `bcachefs device evacuate` on the
# device it was written to, which runs through the same data-update path as the
# others and is synchronous - and checks that the move completed, that nothing
# in the server's kernel complained, that the bytes are the bytes, that the
# file still says what it holds, and that the moved key is still served through
# the data service. It ends with an offline fsck.
#
# Two files, so that what is being asserted is about the key and not about
# moving: a whole-block one (every key is a block multiple, which has always
# worked) and the one with the sector-granular tail.
#
# What it is not: the other half. A mover that wants to *change* the compression
# of such a key has to decode it, and a key that is not whole blocks cannot be
# decoded and written back; the write path refuses that with an error and does
# not crash, and nothing here looks at what happens to the work that cannot be
# done. See doc/gotchas.md.
#
#   nix build .#checks.x86_64-linux.encoded-move -L

{ pkgs, lib, src ? ../../bcachefs-tools }:

let
  kernelBed = import ./kernel-bed.nix { inherit pkgs lib src; };
  inherit (kernelBed) linuxPackages bcachefsModule bcachefsTools;

  common = { ... }: {
    imports = [ ./emulation.nix ];

    boot.kernelPackages = linuxPackages;
    boot.extraModulePackages = [ bcachefsModule ];

    environment.systemPackages = [ pkgs.nfs-utils bcachefsTools ];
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
    MV = "/srv/export/mv"
    MIB = 1048576
    # One MiB and 1000 bytes: the last request ends 1000 bytes into a block, so
    # the key that stores it is two sectors long.
    TAIL_SIZE = MIB + 1000
    BLOCK_SECTORS = 8

    def counter(name):
        return int(client.succeed("cat /sys/kernel/debug/pnfs_bcachefs/%s" % name))

    def ds_counter(name):
        # The service's debugfs directory appears when it starts, so before any
        # traffic there is no counter, and no reads yet is a zero.
        rc, out = server.execute("cat /sys/kernel/debug/encoded_ds/%s" % name)
        return int(out) if rc == 0 else 0

    def blocks(path):
        """What the file says it holds: i_blocks, in 512-byte sectors."""
        return int(server.succeed("stat -c %%b %s" % path).strip())

    def sha(cmd):
        return server.succeed("(%s) | sha256sum" % cmd).split()[0]

    def no_kernel_complaints(why):
        out = server.succeed(
            "dmesg | grep -E 'kernel BUG|BUG:|WARNING: CPU|Oops' || true").strip()
        assert not out, "%s: the server's kernel complained:\n%s" % (why, out[:800])

    def usage():
        return server.succeed("bcachefs fs usage -h %s 2>&1" % MV)

    start_all()
    client.wait_until_succeeds("ping -c1 -w1 server", timeout=120)

    # --- a two-device filesystem whose data all goes to the first -----------------
    # Both targets name `src`, so nothing is moved on its own account: the one move
    # in this test is the one asked for. Background compression is set to what the
    # data is already compressed with, so the move is a copy of the key as it
    # stands and not a recompression - which, for a key that is not whole blocks,
    # is the only kind of move there is.
    # --block_size is pinned: bcachefs format takes the block size from the device,
    # and a small device gets 512-byte blocks where the suites' and a deployment's
    # get 4096. With 512-byte blocks a two-sector key *is* whole blocks, and this
    # test would be about nothing.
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
    client.wait_until_succeeds(
        "mount -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy server:/ /mnt",
        timeout=120)
    for m in (server, client):
        m.succeed("mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug")
    client.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")

    # --- the two files, written through the data service --------------------------
    def put(name, size, char):
        client.succeed(
            "head -c %d /dev/zero | tr '\\000' '%s' | "
            "dd of=/mnt/mv/%s bs=1M iflag=fullblock conv=fsync status=none" %
            (size, char, name))

    w0, e0 = ds_counter("write"), counter("ds_write_err")
    put("whole.bin", 2 * MIB, "W")
    put("tail.bin", TAIL_SIZE, "T")
    client.succeed("sync")
    w1, e1 = ds_counter("write"), counter("ds_write_err")
    server.log("written: service writes %d -> %d, errors %d -> %d" % (w0, w1, e0, e1))
    assert w1 > w0, "nothing was written through the data service, so nothing below is about it"
    assert e1 == e0, "the data service refused a write it was handed (%d)" % (e1 - e0)

    # The premise. A file whose last key is not whole blocks holds a number of
    # sectors that is not a multiple of the block's; if the tail were stored as a
    # whole block the count would be, and this test would be about nothing.
    b_whole, b_tail = blocks(MV + "/whole.bin"), blocks(MV + "/tail.bin")
    server.log("i_blocks: whole.bin %d, tail.bin %d (a block is %d sectors)" %
               (b_whole, b_tail, BLOCK_SECTORS))
    assert b_whole % BLOCK_SECTORS == 0, \
        "whole.bin is whole blocks by construction and holds %d sectors" % b_whole
    assert b_tail % BLOCK_SECTORS != 0, \
        ("tail.bin holds %d sectors, a whole number of blocks: its tail was stored "
         "as a block and not as the sectors the request had, so the key this test "
         "exists for was not made" % b_tail)

    want = {
        "whole.bin": sha("head -c %d /dev/zero | tr '\\000' 'W'" % (2 * MIB)),
        "tail.bin": sha("head -c %d /dev/zero | tr '\\000' 'T'" % TAIL_SIZE),
    }
    chars = {"whole.bin": ("W", 2 * MIB), "tail.bin": ("T", TAIL_SIZE)}
    for name, digest in want.items():
        if sha("cat %s/%s" % (MV, name)) != digest:
            # Say what is there before failing: which bytes differ says whether
            # the data was lost, padded or cut short.
            char, size = chars[name]
            server.log("%s: size %s, want %d; first differing bytes (offset, got, "
                       "want; octal): %s" % (
                name, server.succeed("stat -c %%s %s/%s" % (MV, name)).strip(), size,
                server.execute(
                    "head -c %d /dev/zero | tr '\\000' '%s' | cmp -l - %s/%s 2>&1 | head -8"
                    % (size, char, MV, name))[1].replace("\n", " | ")))
            # Three reads of the same bytes: the server's page cache, the
            # server's direct read (the filesystem's own path, no cache), and the
            # client's, decoded from what the data service sends. They separate
            # "what is stored is wrong" from "what one reader returns is wrong".
            off = (size // 4096) * 4096
            server.log("tail via the server's buffered read: " + server.execute(
                "tail -c %d %s/%s | head -c 24 | od -An -c" % (size - off, MV, name))[1])
            server.log("tail via the server's direct read: " + server.execute(
                "dd if=%s/%s bs=4096 skip=%d count=1 iflag=direct status=none | "
                "head -c 24 | od -An -c" % (MV, name, off // 4096))[1])
            client.succeed("echo 3 > /proc/sys/vm/drop_caches")
            server.log("tail via the client (data service): " + client.execute(
                "tail -c %d /mnt/mv/%s | head -c 24 | od -An -c" % (size - off, name))[1])
            ino = server.succeed("stat -c %%i %s/%s" % (MV, name)).strip()
            server.log("debugfs: " + server.execute("ls /sys/kernel/debug/bcachefs/*/ | head -30")[1])
            server.log("extent keys of inode %s: %s" % (ino, server.execute(
                "cat /sys/kernel/debug/bcachefs/*/extents 2>&1 | grep -F '%s:' | tail -6" % ino)[1]))
            server.log("usage: " + usage())
            server.log("dmesg: " + server.execute("dmesg | tail -15")[1])
            assert False, "%s was not stored as written" % name
    server.log("before the move:\n" + usage())

    # --- a compression change on a key that cannot take one -----------------------
    # The other mover: reconcile asked to recompress. A key that is whole blocks
    # can be decoded and written back; tail.bin's last key is not, and cannot be.
    # Reconcile used to queue it anyway, the write path refused it, and reconcile -
    # which skips an error it does not recognise and leaves the key in its work
    # list - picked it straight up again: the failure counter climbing by millions
    # a second, a reconcile thread busy for good, and the pending compression work
    # never draining. So: the other file is recompressed, this one is left alone,
    # and the work is *gone*, not retried. Before the evacuation, not after: that
    # leaves the filesystem's target device evacuating, and reconcile has nowhere to
    # write.
    uuid = server.succeed("ls /sys/fs/bcachefs | grep -E '^[0-9a-f-]{36}$' | head -1").strip()

    def count(path):
        """A counter's 'since mount' value, from its human-readable form."""
        txt = server.succeed("cat /sys/fs/bcachefs/%s/counters/%s" % (uuid, path))
        word = txt.split("since mount:")[1].split()[0]
        mult = {"k": 1e3, "M": 1e6, "G": 1e9}.get(word[-1], 1)
        return float(word.rstrip("kMG")) * mult

    def key_codecs(name):
        ino = server.succeed("stat -c %%i %s/%s" % (MV, name)).strip()
        out = server.succeed(
            "grep -A2 -F '%s:' /sys/kernel/debug/bcachefs/%s/btrees/extents/keys | "
            "grep -oE 'compress [a-z0-9]+'" % (ino, uuid))
        return out.split("compress ")[1:]

    server.succeed("dmesg -C")
    for name in ("whole.bin", "tail.bin"):
        server.succeed("bcachefs set-file-option --background_compression=lz4 %s/%s" % (MV, name))
    server.succeed("echo 1 > /sys/fs/bcachefs/%s/internal/trigger_reconcile_wakeup" % uuid)

    def whole_recompressed():
        codecs = [c.strip() for c in key_codecs("whole.bin")]
        return bool(codecs) and all(c == "lz4" for c in codecs)
    for _ in range(60):
        if whole_recompressed():
            break
        server.execute("sleep 1")
    if not whole_recompressed():
        server.log("reconcile status:\n" + server.execute("bcachefs reconcile status %s 2>&1" % MV)[1])
        server.log("dmesg: " + server.execute("dmesg | tail -15")[1])
    assert whole_recompressed(), \
        "whole.bin was not recompressed: %s" % key_codecs("whole.bin")
    tail = [c.strip() for c in key_codecs("tail.bin")]
    server.log("tail.bin key codecs after the change: %s" % tail)
    assert tail[-1] == "zstd", \
        "the sector-granular tail key was rewritten (%s): it cannot be decoded and written back" % tail

    # The work has to *drain*: pending compression back to nothing, and the failure
    # counter not climbing.
    def pending():
        return server.succeed(
            "bcachefs reconcile status %s | awk '/compression:/{print $2}'" % MV).strip()
    for _ in range(30):
        if pending() == "0":
            break
        server.execute("sleep 1")
    server.log("reconcile status:\n" + server.succeed("bcachefs reconcile status %s" % MV))
    assert pending() == "0", \
        "reconcile still has %s of compression work pending for a key it cannot change" % pending()
    f0, d0 = count("data_update_fail"), count("reconcile_data")
    server.execute("sleep 5")
    f1, d1 = count("data_update_fail"), count("reconcile_data")
    server.log("over 5 s: data_update_fail %+.0f, reconcile_data %+.0f" % (f1 - f0, d1 - d0))
    assert f1 - f0 < 10000 and d1 - d0 < 10000, \
        ("reconcile is spinning on a key it cannot move: data_update_fail +%.0f and "
         "reconcile_data +%.0f in five seconds" % (f1 - f0, d1 - d0))
    no_kernel_complaints("after the recompression")
    assert "unhandled error from move_extent" not in server.succeed("dmesg"), \
        "reconcile logged an unhandled error from move_extent"
    for name, digest in want.items():
        assert sha("cat %s/%s" % (MV, name)) == digest, "%s was changed by being recompressed" % name

    # --- the move ----------------------------------------------------------------
    # Everything on `src` goes to `dst`: the file data, and the btree with it.
    # evacuate sets the device evacuating, lets reconcile move what is on it, and
    # polls until it is empty. A mover that reached the tail key and panicked
    # would not come back: the command would sit at "no progress" until it timed
    # out, and the server's kernel would say why.
    rc, out = server.execute(
        "timeout 300 bcachefs device evacuate /dev/mapper/mv-a 2>&1 | tr '\\r' '\\n' | tail -6")
    server.log("evacuate: rc=%d\n%s" % (rc, out))
    no_kernel_complaints("after the move")
    assert "Evacuation complete" in out, \
        "the evacuation did not complete (a mover stuck on a key it cannot move?):\n%s" % out
    server.log("after the move:\n" + usage())

    # --- what the move did to the files -------------------------------------------
    for name, digest in want.items():
        assert sha("cat %s/%s" % (MV, name)) == digest, \
            "%s was changed by being moved" % name
    assert blocks(MV + "/whole.bin") == b_whole, "whole.bin changed size in the move"
    assert blocks(MV + "/tail.bin") == b_tail, \
        ("tail.bin holds %d sectors where it held %d: the move did not keep the key "
         "as it was" % (blocks(MV + "/tail.bin"), b_tail))

    # And the moved key is still one the data service serves: read through the
    # layout, from the cold cache, from the device it was moved to.
    r0, re0 = ds_counter("read"), counter("ds_read_err")
    client.succeed("echo 3 > /proc/sys/vm/drop_caches")
    for name, digest in want.items():
        got = client.succeed("sha256sum /mnt/mv/%s" % name).split()[0]
        assert got == digest, "%s read back wrong through the client after the move" % name
    r1, re1 = ds_counter("read"), counter("ds_read_err")
    server.log("after the move: service reads %d -> %d, errors %d -> %d" % (r0, r1, re0, re1))
    assert r1 > r0, "the reads after the move never reached the data service"
    assert re1 == re0, "the data service failed a read of a moved key (%d)" % (re1 - re0)

    # The filesystem still takes a write.
    client.succeed(
        "head -c 65536 /dev/zero | tr '\\000' 'N' | "
        "dd of=/mnt/mv/after.bin bs=1M iflag=fullblock conv=fsync status=none")
    no_kernel_complaints("after a write following the move")

    # --- the filesystem's own books -----------------------------------------------
    # A clean shutdown and a boot, not a stopped nfsd (which leaves nfsdcld
    # spinning on a closed pipe and floods the console). -n: look, do not repair.
    client.execute("umount -l /mnt")
    server.shutdown()
    server.start()
    for dev in ("mv-a", "mv-b"):
        server.wait_until_succeeds("test -e /dev/mapper/%s" % dev, timeout=180)
    rcF, outF = server.execute(
        "bcachefs fsck -n /dev/mapper/mv-a:/dev/mapper/mv-b 2>&1")
    server.log("fsck: rc=%d: %s" % (rcF, outF.strip()[-1500:]))
    assert rcF == 0, "fsck found the moved filesystem inconsistent (rc=%d): %s" % (
        rcF, outF.strip()[-600:])
  '';
}
