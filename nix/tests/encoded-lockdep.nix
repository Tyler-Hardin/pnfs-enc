# The client's read path under the kernel's lock validator, so that a locking bug
# is a report here and not a deadlock in production.
#
# The kernel is the shipped one with PROVE_LOCKING, atomic-sleep checking and
# hung-task detection on (nix/kernel.nix, the `lockdep` variant - a debug build
# nothing else boots), and the bcachefs module is rebuilt against it. The
# workload is the part of the encoded-move battery that reaches the NFS client's
# page cache the way applications do: random reads and writes through mmap that
# fault pages in through ->read_folio and ->readahead (fsx, which verifies every
# byte it reads), a second client doing the same on other files, a reader
# faulting through a mapping of a file the server keeps punching holes in and
# refilling, and a sequential mmap reader. All of it goes through the layout; the
# client's counters say so.
#
# The check is dmesg. Any of the following on any of the three machines fails it:
# a lockdep report (recursive, circular, inconsistent state), a WARNING or BUG,
# a sleep in atomic context, a hung task, a suspicious RCU use, or the validator
# turning itself off (which would be a silent loss of coverage - the same
# message that says a splat happened says nothing was checked afterwards).
#
# What it found: filemap_fault holds mapping.invalidate_lock (shared) across
# ->read_folio, and the layout's read_folio hook then called
# page_cache_ra_unbounded(), which takes the same lock again - a recursive read
# acquisition, which deadlocks the moment any writer of that lock queues between
# the two (doc/gotchas.md 53). The same widening now runs from the fault handler
# (nfs_vm_fault(), before filemap_fault() takes the lock), and the check asserts
# that it ran: random mmap reads reach it.
#
#   nix build .#checks.x86_64-linux.encoded-lockdep -L
#
# The kernel is a from-source debug build, so the first run is a kernel build
# (the same size as the shipped one) and the VMs are slower than in the other
# suites; nothing here asserts speed.

{ pkgs, lib, src ? ../../bcachefs-tools }:

let
  kernelBed = import ./kernel-bed.nix { inherit pkgs lib src; lockdep = true; };
  inherit (kernelBed) linuxPackages bcachefsModule bcachefsTools;

  seqread = pkgs.stdenv.mkDerivation {
    name = "seqread";
    dontUnpack = true;
    buildPhase = ''
      $CC -O2 -Wall -o seqread ${../seqread.c}
    '';
    installPhase = ''
      install -Dm755 seqread $out/bin/seqread
    '';
  };

  common = { ... }: {
    imports = [ ./emulation.nix ];

    boot.kernelPackages = linuxPackages;
    boot.extraModulePackages = [ bcachefsModule ];

    environment.systemPackages = [ pkgs.nfs-utils bcachefsTools seqread pkgs.fio
      (pkgs.writeShellScriptBin "fsx" ''
        exec ${import ../xfstests.nix { inherit pkgs; }}/lib/xfstests/ltp/fsx "$@"
      '') ];
    networking.firewall.enable = false;

    virtualisation.cores = 4;
    virtualisation.memorySize = 4096;
  };
in
pkgs.testers.nixosTest {
  name = "pnfs-bcachefs-encoded-lockdep";
  globalTimeout = 3600;

  nodes = {
    server = { ... }: {
      imports = [ common ];
      boot.kernelModules = [ "bcachefs" ];

      systemd.tmpfiles.rules = [ "d /srv/export 0777 root root -" ];
      virtualisation.testEmulation.disks.ld-a = { size = 512; };

      services.nfs.server.enable = true;
      services.nfs.server.exports = ''
        /srv/export *(rw,fsid=0,insecure,no_subtree_check,crossmnt,pnfs,no_root_squash)
        /srv/export/ld *(rw,fsid=1,insecure,no_subtree_check,pnfs,no_root_squash)
      '';
    };

    client = { ... }: { imports = [ common ]; };
    client2 = { ... }: { imports = [ common ]; };
  };

  testScript = ''
    import re, time

    LD = "/srv/export/ld"
    CM = "/mnt/ld"
    MIB = 1048576
    nodes_by_name = {"server": server, "client": client, "client2": client2}

    # What a lock-validator, a hung-task or a debug-check report looks like. The
    # "turning off" is the validator giving up (BUG: MAX_LOCKDEP_* too low is the
    # other way, and is a BUG: line): after either, nothing is checked.
    BAD = ("kernel BUG|BUG:|WARNING:|Oops|possible recursive locking|"
           "possible circular locking|inconsistent lock state|"
           "possible irq lock inversion|bad unlock balance|lock held when returning|"
           "suspicious RCU usage|blocked for more than|"
           "sleeping function called from invalid context|"
           "turning off the locking correctness validator|Call Trace:")

    def validator_on(stats):
        # /proc/lockdep_stats ends with "debug_locks: 1" while the validator is
        # running and 0 once it has switched itself off.
        mt = re.search(r"debug_locks:\s+(\d)", stats)
        return bool(mt) and mt.group(1) == "1"

    def complaints():
        found = {}
        for name, m in nodes_by_name.items():
            out = m.succeed("dmesg | grep -E '%s' || true" % BAD).strip()
            if out:
                found[name] = out
        return found

    def assert_clean(why):
        found = complaints()
        for name, out in found.items():
            nodes_by_name[name].log("%s: kernel complaints on %s:\n%s" % (why, name, out[:3000]))
            nodes_by_name[name].log("full dmesg tail:\n" + nodes_by_name[name].succeed("dmesg | tail -150"))
        assert not found, "%s: the kernel complained on %s:\n%s" % (
            why, ", ".join(sorted(found)), "\n".join(o[:1200] for o in found.values()))

    def ccount(m, name):
        rc, out = m.execute("cat /sys/kernel/debug/pnfs_bcachefs/%s 2>/dev/null" % name)
        return int(out.strip(), 0) if rc == 0 and out.strip() else 0

    def ds_counter(name):
        rc, out = server.execute("cat /sys/kernel/debug/encoded_ds/%s" % name)
        return int(out) if rc == 0 else 0

    start_all()
    client.wait_until_succeeds("ping -c1 -w1 server", timeout=120)
    client2.wait_until_succeeds("ping -c1 -w1 server", timeout=120)

    # The validator has to be on, or an empty dmesg means nothing. It is a boot
    # configuration of the kernel, so this is the test being valid, not the
    # workload being clean.
    for name, m in nodes_by_name.items():
        cfg = m.succeed("zcat /proc/config.gz")
        for opt in ("CONFIG_PROVE_LOCKING=y", "CONFIG_DEBUG_ATOMIC_SLEEP=y",
                    "CONFIG_DETECT_HUNG_TASK=y"):
            assert opt in cfg, "%s: the kernel was built without %s" % (name, opt)
        stats = m.succeed("cat /proc/lockdep_stats")
        assert validator_on(stats), \
            "%s: the lock validator is not running:\n%s" % (name, stats[-600:])

    server.succeed(
        "bcachefs format --force --block_size=4096 --replicas=1 --compression=zstd "
        "--background_compression=zstd /dev/mapper/ld-a")
    server.succeed("mkdir -p %s" % LD)
    server.succeed("mount -t bcachefs /dev/mapper/ld-a %s" % LD)
    server.succeed("chmod 0777 %s" % LD)
    server.succeed("systemctl restart nfs-server.service")
    server.wait_for_unit("nfs-server.service")
    for c in (client, client2):
        c.succeed("mkdir -p /mnt")
        c.wait_until_succeeds(
            "mount -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy server:/ /mnt",
            timeout=120)
    for m in nodes_by_name.values():
        m.succeed("mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug")
    client.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")

    # Nothing may have been reported before the workload either: a boot-time
    # report is somebody else's bug, but it turns the validator off for the run.
    assert_clean("before the workload")

    # --- the workload ------------------------------------------------------------
    # Files the clients fault through mmap: one the server fills and keeps
    # punching holes in, one written sequentially.
    server.succeed("seqread write %s/seq.bin %d" % (LD, 16 * MIB))
    server.succeed("head -c %d /dev/zero | tr '\\000' 'p' > %s/punch.bin" % (8 * MIB, LD))
    server.succeed("sync")

    def bg(m, cmd, tag):
        m.succeed("rm -f /tmp/%s.rc /tmp/%s.out" % (tag, tag))
        # Through a file: a command with quotes in it cannot be quoted again.
        m.succeed("cat > /tmp/%s.sh <<'EOF'\n%s\nEOF" % (tag, cmd))
        m.succeed("sh -c '(sh /tmp/%s.sh > /tmp/%s.out 2>&1; echo $? > /tmp/%s.rc) &'" % (tag, tag, tag))

    w0, r0 = ccount(client, "ds_write_ok"), ccount(client, "ds_read_ok")
    w20, r20 = ccount(client2, "ds_write_ok"), ccount(client2, "ds_read_ok")
    jobs = [
        (client, "fsx -f -N 3000 -S 5 -l %d %s/fsx1.bin" % (MIB, CM), "f1"),
        (client2, "fsx -f -N 3000 -S 6 -l %d -w 4096 -t 4096 -r 4096 %s/fsx2.bin" % (MIB, CM), "f2"),
        # faults through a mapping of a file whose holes are being punched and
        # refilled underneath it by the server: the client's cache is revalidated
        # and invalidated while faults are in flight
        (client2, "fio --name=mm --filename=%s/punch.bin --ioengine=mmap --rw=randread "
                  "--bs=4k --size=%d --runtime=45 --time_based --direct=0 --output=/dev/null"
                  % (CM, 8 * MIB), "fio"),
        (server, "i=0; while [ $i -lt 400 ]; do o=$(( (i * 7919 %% 1900) * 4096 )); "
                 "fallocate -p -o $o -l 8192 %s/punch.bin; "
                 "head -c 8192 /dev/zero | tr '\\000' q | dd of=%s/punch.bin bs=8192 "
                 "seek=$((o / 8192)) conv=notrunc status=none; i=$((i+1)); done" % (LD, LD), "punch"),
        (client, "i=0; while [ $i -lt 6 ]; do seqread mmap %s/seq.bin %d || exit 1; "
                 "echo 3 > /proc/sys/vm/drop_caches; i=$((i+1)); done" % (CM, 16 * MIB), "seq"),
    ]
    for m, cmd, tag in jobs:
        bg(m, cmd, tag)

    t0 = time.time()
    done = set()
    while len(done) < len(jobs) and time.time() - t0 < 1500:
        for m, cmd, tag in jobs:
            if tag in done:
                continue
            rc, out = m.execute("cat /tmp/%s.rc" % tag)
            if rc == 0 and out.strip():
                done.add(tag)
                tail = m.execute("tail -c 300 /tmp/%s.out" % tag)[1].strip()
                server.log("job %s finished rc=%s: %s" % (tag, out.strip(), tail))
                assert out.strip() == "0", "job %s failed rc=%s: %s" % (tag, out.strip(), tail)
        server.execute("sleep 3")
    hung = [tag for _, _, tag in jobs if tag not in done]
    if hung:
        assert_clean("jobs %s did not finish (a deadlock?)" % hung)
    assert not hung, "jobs %s did not finish in 1500 s" % hung

    # The workload has to have gone through the layout, or it tested nothing.
    w1, r1 = ccount(client, "ds_write_ok"), ccount(client, "ds_read_ok")
    w21, r21 = ccount(client2, "ds_write_ok"), ccount(client2, "ds_read_ok")
    rf_exp = ccount(client, "rf_expanded") + ccount(client2, "rf_expanded")
    server.log("data service through the layout: client writes +%d reads +%d, "
               "client2 writes +%d reads +%d; client readahead calls %d; "
               "fault-path expansions (both clients) %d"
               % (w1 - w0, r1 - r0, w21 - w20, r21 - r20,
                  ccount(client, "ra_calls"), rf_exp))
    assert w1 > w0 and r1 > r0, "client never used the data service (writes %d, reads %d)" % (w1 - w0, r1 - r0)
    assert w21 > w20 and r21 > r20, "client2 never used the data service"
    # ... and through the fault handler's expansion (bc_expand_fault(): the one
    # place the layout starts a read of a whole unit from a page fault), or the
    # validator saying nothing about it means nothing: this is the code that used
    # to sit in ->read_folio and took invalidate_lock a second time.
    assert rf_exp > 0, "no mmap fault reached the fault-path expansion (rf_expanded 0)"

    assert_clean("after the workload")
    for name, m in nodes_by_name.items():
        stats = m.succeed("cat /proc/lockdep_stats")
        assert validator_on(stats), \
            "%s: the lock validator turned itself off during the run:\n%s" % (name, stats[-600:])

    # And the data is what the server holds, through the page cache and not.
    for f in ("fsx1.bin", "fsx2.bin"):
        server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
        want = server.succeed("sha256sum %s/%s" % (LD, f)).split()[0]
        for c in (client, client2):
            c.succeed("echo 3 > /proc/sys/vm/drop_caches")
            assert c.succeed("sha256sum %s/%s" % (CM, f)).split()[0] == want, \
                "a client reads %s differently from the server" % f

    client.execute("umount -l /mnt")
    client2.execute("umount -l /mnt")
    server.shutdown()
    server.start()
    server.wait_until_succeeds("test -e /dev/mapper/ld-a", timeout=180)
    rcF, outF = server.execute("bcachefs fsck -n /dev/mapper/ld-a 2>&1")
    server.log("fsck: rc=%d: %s" % (rcF, outF.strip()[-1200:]))
    assert rcF == 0, "fsck found the filesystem inconsistent (rc=%d): %s" % (rcF, outF.strip()[-600:])
  '';
}
