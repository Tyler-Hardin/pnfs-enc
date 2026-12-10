# What a file whose size ends inside a block is, through read(2) and through mmap(2).
#
# Every extent key the data service makes is a whole number of blocks (gotcha 52), so
# a file's last block holds the tail and then zeros to the block's end, and the file
# size - not the key - says where the file stops. The question this answers is the one a
# user asks: does the tail come back, and come back right, however it is read or
# written, on the client (whose reads and writes go through the data service) and on the
# server (an ordinary bcachefs)? For each of a set of sizes that end inside a block, at
# a block, just past one, and a megabyte and a bit:
#
#   1. written whole from the client (one write(2), fsync), then read cold - page cache
#      dropped on both machines - by read(2) at several chunk sizes and by a shared
#      mapping, on the client and on the server. The tail is there and is right; the
#      bytes between the end of the file and the end of its last page read as zero; a
#      page wholly beyond the end of the file is SIGBUS; a read at the end returns 0;
#   2. its last bytes overwritten through a shared mapping on the CLIENT, with junk also
#      stored past the end of the file in the same page (legal, and never to reach the
#      file), msync(MS_SYNC); then read cold on both machines: the patch is there, and
#      the junk is not;
#   3. the file extended from the server (truncate up) - the bytes that were past the
#      end must now be zero, not the junk and not anything the key's block held - and
#      read cold on both;
#   4. the same patch-and-junk through a shared mapping on the SERVER, read cold on both;
#   5. truncated down into the tail and extended again: the bytes in between are zero.
#
# Every step is checked against a model of the file, so a block read from the wrong
# place, a tail that is short or long, a junk byte that survived and a zero that is not
# all fail by name. Afterwards the filesystem is checked for keys that are not whole
# blocks (dev/find-sector-keys.sh) and offline with fsck.
#
#   nix build .#checks.x86_64-linux.encoded-mmap -L

{ pkgs, lib, src ? ../../bcachefs-tools }:

let
  kernelBed = import ./kernel-bed.nix { inherit pkgs lib src; };
  inherit (kernelBed) linuxPackages bcachefsModule bcachefsTools;

  mmaptail = pkgs.stdenv.mkDerivation {
    name = "mmaptail";
    dontUnpack = true;
    buildPhase = ''
      $CC -O2 -Wall -o mmaptail ${../mmaptail.c}
    '';
    installPhase = ''
      install -Dm755 mmaptail $out/bin/mmaptail
    '';
  };

  findSectorKeys = ../../dev/find-sector-keys.sh;

  common = { ... }: {
    imports = [ ./emulation.nix ];

    boot.kernelPackages = linuxPackages;
    boot.extraModulePackages = [ bcachefsModule ];

    environment.systemPackages = [ pkgs.nfs-utils bcachefsTools mmaptail ];
    networking.firewall.enable = false;

    virtualisation.cores = 4;
    virtualisation.memorySize = 4096;
  };
in
pkgs.testers.nixosTest {
  name = "pnfs-bcachefs-encoded-mmap";
  globalTimeout = 1800;

  nodes = {
    server = { ... }: {
      imports = [ common ];
      boot.kernelModules = [ "bcachefs" ];

      systemd.tmpfiles.rules = [ "d /srv/export 0777 root root -" ];
      virtualisation.testEmulation.disks.mm-a = { size = 256; };

      services.nfs.server.enable = true;
      services.nfs.server.exports = ''
        /srv/export *(rw,fsid=0,insecure,no_subtree_check,crossmnt,pnfs,no_root_squash)
        /srv/export/mm *(rw,fsid=1,insecure,no_subtree_check,pnfs,no_root_squash)
      '';
    };

    client = { ... }: {
      imports = [ common ];
    };
  };

  testScript = ''
    MM = "/srv/export/mm"
    CM = "/mnt/mm"
    PG = 4096
    MIB = 1048576
    # Sizes that end inside a block, at one, just past one, and large; 1 and 100 are
    # smaller than a codec shrinks, so they go through the MDS, which is the point:
    # the same answers whichever way they were written.
    SIZES = [1, 100, 1000, 4095, 4096, 4097, 8191, 5 * PG + 17, 262144 + 1, MIB + 1000]

    def ds_counter(name):
        rc, out = server.execute("cat /sys/kernel/debug/encoded_ds/%s" % name)
        return int(out) if rc == 0 else 0

    failures = []

    def fail(size, step, msg):
        failures.append("size %d, %s: %s" % (size, step, msg))
        server.log("FAIL size %d, %s: %s" % (size, step, msg))

    def cold():
        # A writer's own mapping may still hold what it stored past the end of the
        # file; what matters is what the *file* holds, so read from cold.
        server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
        client.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")

    def segstr(segs):
        return " ".join("%d:%d:%d" % s for s in segs)

    def put(segs, a, b, seed):
        return [s for s in segs] + [(a, b, seed)]

    def clip(segs, t):
        return [(a, min(b, t), seed) for (a, b, seed) in segs if a < t]

    def verify(size, step, total, segs):
        """The file against the model, on the client and on the server."""
        for who, m, path in (("client", client, CM), ("server", server, MM)):
            rc, out = m.execute("mmaptail check %s/f%d %d %s 2>&1" % (path, size, total, segstr(segs)))
            if rc != 0:
                fail(size, step, "%s: rc=%d %s" % (who, rc, out.strip().replace("\n", " | ")[:300]))

    start_all()
    client.wait_until_succeeds("ping -c1 -w1 server", timeout=120)

    server.succeed(
        "bcachefs format --force --block_size=4096 --replicas=1 --compression=zstd "
        "/dev/mapper/mm-a")
    server.succeed("mkdir -p %s" % MM)
    server.succeed("mount -t bcachefs /dev/mapper/mm-a %s" % MM)
    server.succeed("chmod 0777 %s" % MM)
    server.succeed("systemctl restart nfs-server.service")
    server.wait_for_unit("nfs-server.service")
    client.succeed("mkdir -p /mnt")
    client.wait_until_succeeds(
        "mount -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy server:/ /mnt", timeout=120)
    for m in (server, client):
        m.succeed("mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug")
    client.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")

    # The tool agrees with itself first: a wrong model must fail, or every
    # "passed" below means nothing.
    client.succeed("mmaptail gen %s/selftest 5000 0:5000:1" % CM)
    client.succeed("mmaptail check %s/selftest 5000 0:5000:1" % CM)
    rc, _ = client.execute("mmaptail check %s/selftest 5000 0:5000:2" % CM)
    assert rc == 1, "the checker accepted a file that is not the model (rc=%d)" % rc
    rc, _ = client.execute("mmaptail check %s/selftest 5001 0:5001:1" % CM)
    assert rc == 1, "the checker accepted a file of the wrong size (rc=%d)" % rc

    ds_before = (ds_counter("write"), ds_counter("read"))

    for S in SIZES:
        f = "f%d" % S
        w0, r0 = ds_counter("write"), ds_counter("read")

        # 1. written whole from the client, read cold ------------------------------
        client.succeed("mmaptail gen %s/%s %d 0:%d:1" % (CM, f, S, S))
        w1 = ds_counter("write")
        cold()
        segs = [(0, S, 1)]
        verify(S, "1 cold read", S, segs)
        r1 = ds_counter("read")

        # 2. the last bytes overwritten through a mapping on the client, with junk
        #    stored past the end of the file in the same page --------------------
        a = max(0, S - 100)
        client.succeed("mmaptail mwrite %s/%s %d %d 2" % (CM, f, a, S))
        cold()
        segs = put(segs, a, S, 2)
        verify(S, "2 client mmap write", S, segs)

        # 3. extended from the server: what was past the end must now be zero --------
        T = S + 3 * PG + 123
        server.succeed("mmaptail trunc %s/%s %d" % (MM, f, T))
        cold()
        segs = put(segs, S, T, 0)
        verify(S, "3 truncate up", T, segs)

        # 4. a patch and junk through a mapping on the server -----------------------
        b = max(0, S - 50)
        server.succeed("mmaptail mwrite %s/%s %d %d 3" % (MM, f, b, T))
        # (the mapping covers the extended file: its junk lies past T, in the last page)
        cold()
        segs = put(segs, b, T, 3)
        verify(S, "4 server mmap write", T, segs)

        # 5. truncated down into the tail, then extended again -----------------------
        D = max(1, S - 37)
        U = S + 5000
        server.succeed("mmaptail trunc %s/%s %d" % (MM, f, D))
        cold()
        segs = clip(segs, D)
        verify(S, "5a truncate down", D, segs)
        server.succeed("mmaptail trunc %s/%s %d" % (MM, f, U))
        cold()
        segs = put(segs, D, U, 0)
        verify(S, "5b truncate up", U, segs)

        server.log("size %7d: data service writes +%d reads +%d (write %d, then cold reads)" %
                   (S, w1 - w0, r1 - r0, w1 - w0))

    # The big one must have used the data service, or this tested the MDS only.
    wN, rN = ds_counter("write"), ds_counter("read")
    server.log("data service over the whole run: writes +%d reads +%d" %
               (wN - ds_before[0], rN - ds_before[1]))
    if wN - ds_before[0] <= 0:
        fail(0, "route", "no write went through the data service")
    if rN - ds_before[1] <= 0:
        fail(0, "route", "no read went through the data service")

    # Every key the service made is a whole number of blocks.
    rc, out = server.execute("bash ${findSectorKeys} %s 2>&1" % MM)
    server.log("find-sector-keys: rc=%d %s" % (rc, out.strip()[-300:]))
    if rc != 0:
        fail(0, "keys", "a key that is not whole blocks (rc=%d): %s" % (rc, out.strip()[-300:]))
    if "examined 0 extent" in out:
        fail(0, "keys", "the key check examined no keys, so it proved nothing")

    dm = server.succeed("dmesg | grep -E 'kernel BUG|BUG:|WARNING: CPU|Oops|misaligned write' || true").strip()
    if dm:
        fail(0, "dmesg", dm[:600])

    assert not failures, "%d failure(s):\n  %s" % (len(failures), "\n  ".join(failures))

    # --- offline fsck on a clean shutdown -------------------------------------------
    server.shutdown()
    server.start()
    server.wait_for_unit("multi-user.target")
    rcF, outF = server.execute("bcachefs fsck -n /dev/mapper/mm-a 2>&1")
    server.log("fsck: rc=%d: %s" % (rcF, outF.strip()[-800:]))
    assert rcF == 0, "fsck found the filesystem inconsistent (rc=%d): %s" % (rcF, outF.strip()[-500:])
  '';
}
