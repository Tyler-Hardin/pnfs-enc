# NOT A FLAKE CHECK. The harness that proved dev/find-sector-keys.sh and
# dev/migrate-sector-keys.sh against filesystems made by the OLD data service (the one
# that ended keys mid-block), which the current build can no longer produce.
#
# It is the old encoded-move test (the tree at commit b665323, whose module makes such
# keys) with the migration scenario appended after its two files are written. To re-run it:
#
#   git archive b665323 | tar -x -C /tmp/old && cd /tmp/old
#   cp <repo>/nix/tests/legacy-migration.nix nix/tests/encoded-move.nix
#   cp <repo>/dev/find-sector-keys.sh <repo>/dev/migrate-sector-keys.sh dev/
#   nix build "path:/tmp/old#checks.x86_64-linux.encoded-move" -L
#
# The scenario: a dry run changes nothing; --go refuses while nfsd has a client; --limit 1
# rewrites one file; a full run skips a hard-linked pair and rewrites the rest with
# contents, mode, owner, mtime and xattrs preserved and a sparse file still sparse; once
# the second link is gone the last run finishes clean; a second run is a no-op; the client
# reads everything right; an offline fsck is clean. Passed on 2026-12-10.
#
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

    environment.systemPackages = [ pkgs.nfs-utils bcachefsTools pkgs.attr pkgs.acl pkgs.e2fsprogs ];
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

    # mig2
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

    MIG = "FIND_SECTOR_KEYS=${../../dev/find-sector-keys.sh} bash ${../../dev/migrate-sector-keys.sh}"
    FSK = "bash ${../../dev/find-sector-keys.sh}"

    # ---- files the OLD service made, of the kinds a migration must get right ---------
    put("perm.bin", MIB + 300, "P")                       # a tail; metadata to preserve
    put("sparse.bin", 1000, "S")                          # a tail, written then extended sparsely
    put("h1.bin", MIB + 500, "H")                         # a tail with a second hard link
    server.succeed("chown 1234:5678 %s/perm.bin && chmod 0640 %s/perm.bin" % (MV, MV))
    server.succeed("setfattr -n user.keep -v precious %s/perm.bin" % MV)
    server.succeed("touch -d '2020-02-03 04:05:06' %s/perm.bin" % MV)
    server.succeed("truncate -s 3000000 %s/sparse.bin" % MV)
    server.succeed("ln %s/h1.bin %s/h2.bin" % (MV, MV))
    put("whole2.bin", 2 * MIB, "Z")                       # whole blocks: must be left alone

    def meta(name):
        return server.succeed(
            "stat -c '%%s %%f %%u %%g %%Y' %s/%s; getfattr -h -d -m - --absolute-names %s/%s 2>/dev/null | grep -v '^# file' || true"
            % (MV, name, MV, name))
    def ino(name):
        return server.succeed("stat -c %%i %s/%s" % (MV, name)).strip()
    def digest(name):
        return sha("cat %s/%s" % (MV, name))

    names = ["tail.bin", "perm.bin", "sparse.bin", "h1.bin", "h2.bin", "whole.bin", "whole2.bin"]
    server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
    D0 = {n: digest(n) for n in names}
    M0 = {n: meta(n) for n in names}
    I0 = {n: ino(n) for n in names}

    rc, out = server.execute("%s %s 2>&1" % (FSK, MV))
    server.log("MIG detector before:\n%s" % out)
    assert rc == 1, "the detector found nothing on a filesystem the old service wrote (rc=%d)" % rc
    for n in ("tail.bin", "perm.bin", "sparse.bin", "h1.bin"):
        assert n in out, "the detector missed %s" % n
    assert "whole2.bin" not in out and "whole.bin" not in out.replace("tail.bin", ""), \
        "the detector listed a whole-block file"

    # 1. a dry run changes nothing
    rc, out = server.execute("%s %s 2>&1" % (MIG, MV))
    server.log("MIG dry run rc=%d:\n%s" % (rc, out))
    assert rc == 1 and "would rewrite" in out and "nothing was changed" in out, "dry run: rc=%d" % rc
    assert {n: ino(n) for n in names} == I0, "a dry run changed an inode"

    # 2. it refuses to run while nfsd has clients
    rc, out = server.execute("%s %s --go 2>&1" % (MIG, MV))
    server.log("MIG --go with clients rc=%d: %s" % (rc, out.strip()[-300:]))
    assert rc == 2 and "nfsd has" in out, "it ran against a server with clients (rc=%d)" % rc
    assert {n: ino(n) for n in names} == I0, "a refused run changed an inode"

    # 3. one file, the smallest
    rc, out = server.execute("%s %s --go --force-nfs --limit 1 2>&1" % (MIG, MV))
    server.log("MIG --limit 1 rc=%d:\n%s" % (rc, out))
    assert "rewrote 1/" in out, "it did not rewrite one file"
    changed = [n for n in names if ino(n) != I0[n]]
    assert len(changed) == 1, "expected exactly one file rewritten, got %s" % changed

    # 4. everything it can
    rc, out = server.execute("%s %s --go --force-nfs 2>&1" % (MIG, MV))
    server.log("MIG --go rc=%d:\n%s" % (rc, out))
    assert rc == 1, "expected 1 (the hard-linked pair is skipped), got %d" % rc
    assert "SKIP (hard link count 2)" in out, "the hard-linked file was not skipped"
    server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
    for n in names:
        assert digest(n) == D0[n], "%s: contents changed" % n
        assert meta(n) == M0[n], "%s: metadata changed: %r -> %r" % (n, M0[n], meta(n))
    for n in ("tail.bin", "perm.bin", "sparse.bin"):
        assert ino(n) != I0[n], "%s was not rewritten" % n
    for n in ("h1.bin", "h2.bin", "whole.bin", "whole2.bin"):
        assert ino(n) == I0[n], "%s was rewritten but should not have been" % n
    # the sparse file is still sparse, not a 3 MB file of zeros
    allocated = int(server.succeed("stat -c %%b %s/sparse.bin" % MV).strip()) * 512
    assert allocated < 1000000, "sparse.bin was densified: %d bytes allocated" % allocated
    # what is left is exactly the hard-linked pair
    rc, out = server.execute("%s %s 2>&1" % (FSK, MV))
    assert rc == 1 and "h1.bin" in out and "tail.bin" not in out and "perm.bin" not in out, out
    assert not server.succeed("find %s -name '.migrate.*'" % MV).strip(), "a temporary file was left behind"

    # 5. unlink the second link and finish
    server.succeed("rm %s/h2.bin" % MV)
    rc, out = server.execute("%s %s --go --force-nfs 2>&1" % (MIG, MV))
    server.log("MIG --go (last) rc=%d:\n%s" % (rc, out))
    assert rc == 0 and "every key is a whole number of blocks" in out, "rc=%d" % rc
    server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
    assert digest("h1.bin") == D0["h1.bin"], "h1.bin contents changed"
    rc, out = server.execute("%s %s 2>&1" % (FSK, MV))
    assert rc == 0, "keys remain after the migration: %s" % out
    # a second run is a no-op
    rc, out = server.execute("%s %s --go --force-nfs 2>&1" % (MIG, MV))
    assert rc == 0 and "nothing to do" in out, "second run: rc=%d %s" % (rc, out)

    # and the client still reads everything right
    client.succeed("echo 3 > /proc/sys/vm/drop_caches")
    for n in ("tail.bin", "perm.bin", "sparse.bin", "h1.bin", "whole2.bin"):
        got = client.succeed("(cat /mnt/mv/%s) | sha256sum" % n).split()[0]
        assert got == D0[n], "%s reads wrong through the client after the migration" % n
    no_kernel_complaints("after the migration")

    server.shutdown()
    server.start()
    server.wait_for_unit("multi-user.target")
    rcF, outF = server.execute("bcachefs fsck -n /dev/mapper/mv-a:/dev/mapper/mv-b 2>&1")
    server.log("fsck: rc=%d: %s" % (rcF, outF.strip()[-600:]))
    assert rcF == 0, "fsck after the migration: rc=%d %s" % (rcF, outF.strip()[-400:])
  '';
}
