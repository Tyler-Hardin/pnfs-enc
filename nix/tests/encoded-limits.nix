# What an encoded write does at the edges of what it is allowed to take: the
# owner's quota, and the filesystem's own free space.
#
# The data service stores a client's compressed unit through the filesystem's
# own write path, and the two limits that path enforces for every other writer
# are easy to bypass, or to enforce wrongly, from outside it:
#
#  - QUOTA. A write that does not reserve quota is checked against the limit
#    anyway, and refused past a hard limit *without being charged* - while the
#    file grows. The owner's count is then short by exactly the sectors the
#    write added, and freeing them later is a count going negative, which the
#    quota code BUG()s on. So this checks three things: a write past a hard
#    limit fails, the count is what the file really holds, and deleting the
#    file returns it to zero (and does not oops).
#
#  - ENOSPC and EDQUOT on an overwrite. A write over data the file already holds
#    needs no new space and adds no usage, and the direct write path is allowed
#    to proceed on a full filesystem and at a quota limit for that reason. An
#    encoded write that was refused up front there was refused for nothing, and
#    the application saw it: an overwrite of an allocated range on a full
#    filesystem came back ENOSPC. The data service's own write counters are
#    checked as well as the result, because the point is that the service takes
#    the write - a result that is right because the write went somewhere else
#    would not be the thing being fixed.
#
#    What this was seen to do on the module without the fix, for the record:
#    the quota arm let a write past the hard limit through while charging only
#    what fit (the file held 6 MiB, the owner was charged 4), and removing the
#    file then took the owner's count negative - `kernel BUG at
#    fs/bcachefs/fs/quota.c:238`, an oops on the server - and the ENOSPC arm
#    failed with ENOSPC on the overwrite.
#
# Two small bcachefs filesystems on one server, one with user quotas and one
# without, both exported to a client under the layout type. The kernel and the
# module are the bcachefs suite's own (kernel-bed.nix), so this costs a boot and
# not a build. It ends with an offline `bcachefs fsck -n` of both: the
# accounting these arms exercise is exactly what fsck checks and nothing else
# in them reads.
#
#   nix build .#checks.x86_64-linux.encoded-limits -L

{ pkgs, lib, src ? ../../bcachefs-tools }:

let
  kernelBed = import ./kernel-bed.nix { inherit pkgs lib src; };
  inherit (kernelBed) linuxPackages bcachefsModule bcachefsTools;

  # Set a user's hard quota and read the user's usage, by fd (see qlim.c).
  qlim = pkgs.stdenv.mkDerivation {
    name = "qlim";
    dontUnpack = true;
    buildPhase = ''
      $CC -O2 -Wall -o qlim ${../qlim.c}
    '';
    installPhase = ''
      install -Dm755 qlim $out/bin/qlim
    '';
  };

  # A forged-WRITE client for the data service (see dswrite.c), and the forger
  # that also finds a file's handle (see fixtures/dsforge.c).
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
  dsforge = import ./fixtures/dsforge.nix { inherit pkgs; };

  common = { ... }: {
    imports = [ ./emulation.nix ];

    boot.kernelPackages = linuxPackages;
    # The client needs the module too, though only as the codec's provider: it
    # is loaded by name when a layout asks for it.
    boot.extraModulePackages = [ bcachefsModule ];

    environment.systemPackages = [ pkgs.nfs-utils bcachefsTools qlim dswrite dsforge pkgs.zstd ];
    networking.firewall.enable = false;

    virtualisation.cores = 4;
    virtualisation.memorySize = 4096;
  };

  exportOpts = "rw,insecure,no_subtree_check,pnfs,no_root_squash";
in
pkgs.testers.nixosTest {
  name = "pnfs-bcachefs-encoded-limits";
  globalTimeout = 1800;

  nodes = {
    server = { ... }: {
      imports = [ common ];
      boot.kernelModules = [ "bcachefs" ];

      systemd.tmpfiles.rules = [ "d /srv/export 0777 root root -" ];

      # Small on purpose: the second one has to be filled, and a filesystem this
      # size is full in seconds. The quota one is only big enough that the
      # limits are the quota's, not the disk's.
      virtualisation.testEmulation.disks = {
        lim-quota = { size = 512; };
        lim-full = { size = 256; };
        lim-small = { size = 128; };
        # 2 GiB: 4 MiB buckets, which bcachefs wants 512 of, so that a unit of 2 MiB
        # has a bucket to land in (a sparse image; nothing is written to most of it)
        lim-big = { size = 2048; };
      };

      services.nfs.server.enable = true;
      services.nfs.server.exports = ''
        /srv/export *(rw,fsid=0,insecure,no_subtree_check,crossmnt,pnfs,no_root_squash)
        /srv/export/quota *(${exportOpts},fsid=1)
        /srv/export/full *(${exportOpts},fsid=2)
        /srv/export/small *(${exportOpts},fsid=3)
        /srv/export/big *(${exportOpts},fsid=4)
      '';
    };

    client = { ... }: {
      imports = [ common ];
    };
  };

  testScript = ''
    import re, shlex, struct

    QUOTA = "/srv/export/quota"
    UID_OWNER = 4242
    MIB = 1048576

    def counter(name):
        return int(client.succeed("cat /sys/kernel/debug/pnfs_bcachefs/%s" % name))

    def ds_counter(name):
        # The service's debugfs directory appears when it starts, which is the
        # first layout a client is handed - so before any traffic there is no
        # counter, and no writes yet is a zero.
        rc, out = server.execute("cat /sys/kernel/debug/encoded_ds/%s" % name)
        return int(out) if rc == 0 else 0

    def usage():
        """The owner's usage in bytes, and the limit in KiB."""
        out = server.succeed("qlim get %s %d" % (QUOTA, UID_OWNER)).strip()
        kv = dict(item.split("=") for item in out.split())
        return int(kv["used"]), int(kv["hard"])

    def blocks_bytes(path):
        """What the file says it holds: i_blocks, in bytes."""
        return 512 * int(server.succeed("stat -c %%b %s" % path).strip())

    def fill(char, size, path, extra="conv=fsync", seek=0, uid=None):
        """A compressible run of CHAR, written through the mount - as UID, if
        given, and as root if not."""
        cmd = ("head -c %d /dev/zero | tr '\\000' '%s' | "
               "dd of=%s bs=1M seek=%d iflag=fullblock %s status=none 2>&1" %
               (size, char, path, seek, extra))
        if uid is not None:
            cmd = ("setpriv --reuid=%d --regid=%d --clear-groups sh -c %s" %
                   (uid, uid, shlex.quote(cmd)))
        return cmd

    def sha(cmd):
        return server.succeed("(%s) | sha256sum" % cmd).split()[0]

    def remount():
        """Make the client let go of every file it has touched. It holds a file
        open until the last of its contexts is closed, and the CLOSE of the one a
        write held is asynchronous: a file removed before that is renamed to
        .nfsXXXX instead (a "silly rename"), and the inode - and the owner's charge
        for it - lives until the client lets go, however long that takes on a busy
        host. Unmounting waits for all of it, so removing a file afterwards is
        removing a file nobody has open."""
        client.succeed("timeout 300 sh -c 'sync; umount /mnt'")
        client.succeed(MOUNT)

    def wait_uncharged(why):
        """The owner's usage back at zero. A removed file's inode goes when the
        last reference does, and nfsd may hold one for a moment, so drop what
        can be dropped and look for a while - the count must *arrive* at zero,
        which is the assertion, not be there the instant after rm."""
        used = None
        for _ in range(60):
            server.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
            used = usage()[0]
            if used == 0:
                return
            server.execute("sleep 1")
        # Say what still holds it before failing: an inode lives while anything
        # references it, so a charge that outlasts the file is either a leak or a
        # holder, and which it is decides what to look at.
        server.log("still charged %d after removal; the directory: %s" %
                   (used, server.execute("ls -la %s" % QUOTA)[1]))
        server.log("nfsd state: " + server.execute(
            "cat /proc/fs/nfsd/clients/*/states 2>&1 | head -40")[1])
        assert False, "%s: the file is gone and %d bytes are still charged" % (why, used)

    def no_kernel_complaints(why):
        out = server.succeed(
            "dmesg | grep -E 'kernel BUG|BUG:|WARNING: CPU|Oops' || true").strip()
        assert not out, "%s: the server's kernel complained:\n%s" % (why, out[:800])

    start_all()
    client.wait_until_succeeds("ping -c1 -w1 server", timeout=120)

    # --- two filesystems, one with user quotas ---------------------------------
    # usrquota is a format-time option; compression is the filesystem default, so
    # that a client's zstd unit is the policy and not a policy mismatch. The block
    # size is pinned: format takes it from the device, and a small one gets 512
    # where the suites' devices and a deployment's get 4096.
    server.succeed("mkfs.bcachefs -f -L limq --block_size=4096 --replicas=1 --compression=zstd "
                   "--usrquota /dev/mapper/lim-quota")
    server.succeed("mkfs.bcachefs -f -L limf --block_size=4096 --replicas=1 --compression=zstd "
                   "/dev/mapper/lim-full")
    # 512-byte blocks, on purpose: this one is the filesystem the data service must
    # not serve (see the arm below).
    server.succeed("mkfs.bcachefs -f -L lims --block_size=512 --replicas=1 "
                   "--compression=zstd /dev/mapper/lim-small")
    # A unit ceiling above what one bio can read (1 MiB): no layout is offered
    # (unit_max is 0) and the arm below forges requests at it.
    server.succeed("mkfs.bcachefs -f -L limb --block_size=4096 --replicas=1 --compression=zstd "
                   "--encoded_extent_max=2M --bucket_size=4M /dev/mapper/lim-big")
    server.succeed("mkdir -p /srv/export/quota /srv/export/full /srv/export/small /srv/export/big")
    server.succeed("mount -t bcachefs /dev/mapper/lim-big /srv/export/big")
    server.succeed("chmod 0777 /srv/export/big")
    server.succeed("mount -t bcachefs /dev/mapper/lim-small /srv/export/small")
    server.succeed("chmod 0777 /srv/export/small")
    server.succeed("mount -t bcachefs /dev/mapper/lim-quota /srv/export/quota")
    server.succeed("mount -t bcachefs /dev/mapper/lim-full /srv/export/full")
    server.succeed("chmod 0777 /srv/export/quota /srv/export/full")
    # nfsd is up from boot with the exports in /etc/exports; the filesystems were
    # mounted over their directories since, so the kernel's export tables are
    # re-read - not nfsd restarted. Stopping nfsd leaves nfsdcld spinning on a
    # closed pipe ("cld_pipe_read_msg: pipe read failed: Broken pipe"), which floods
    # the serial console and, on a busy host, wedges the stop itself and the driver's
    # shell with it (doc/gotchas.md). The test ends in a shutdown instead.
    server.succeed("exportfs -ra")
    server.wait_for_unit("nfs-server.service")

    client.succeed("mkdir -p /mnt")
    MOUNT = "mount -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy server:/ /mnt"
    client.wait_until_succeeds(MOUNT, timeout=120)
    for m in (server, client):
        m.succeed("mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug")
    client.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")

    # The setup has to be what the arms assume, or they say nothing: the module
    # has quota compiled in (a DKMS-style build only gets it if the kernel has
    # CONFIG_QUOTA), and the limit round-trips.
    server.succeed("qlim set %s %d 4096" % (QUOTA, UID_OWNER))
    used, hard = usage()
    assert hard == 4096, "the hard limit did not take: %d KiB" % hard
    assert used == 0, "a fresh owner already has %d bytes charged" % used

    # A file owned by the quota's user, made on the server (the client writes as
    # root, with no_root_squash, and quota is charged to the inode's owner and
    # not to whoever writes).
    def make_owned(name):
        server.succeed("touch %s/%s && chmod 0666 %s/%s && chown %d:%d %s/%s" %
                       (QUOTA, name, QUOTA, name, UID_OWNER, UID_OWNER, QUOTA, name))

    # --- QUOTA ---------------------------------------------------------------
    # The writes here are the quota's user's own, not root's. CAP_SYS_RESOURCE
    # exempts a writer from a hard limit (bcachefs's ignore_hardlimit(), as in
    # the VFS quota code), and root has it: a root writer is never refused
    # whatever it is charged, which is the right behaviour and no test of the
    # limit. The data service authenticates as the caller, so this is what it
    # sees too.
    # (1) A write under the limit goes through the data service and is charged
    # exactly what the file holds.
    make_owned("owned.bin")
    w0, e0 = ds_counter("write"), counter("ds_write_err")
    out = client.succeed(fill("A", 2 * MIB, "/mnt/quota/owned.bin", uid=UID_OWNER))
    w1, e1 = ds_counter("write"), counter("ds_write_err")
    used, _ = usage()
    held = blocks_bytes(QUOTA + "/owned.bin")
    client.log("quota (1) under the limit: service writes %d -> %d, errors %d -> %d; "
               "charged %d, file holds %d" % (w0, w1, e0, e1, used, held))
    assert w1 > w0, "the write never reached the data service, so nothing below is about it"
    assert e1 == e0, "the data service refused a write that was under the limit"
    assert used == 2 * MIB, "2 MiB written, %d bytes charged" % used
    assert held == used, \
        "the owner is charged %d bytes for a file that holds %d" % (used, held)

    # (2) A write past the hard limit fails. The file is 2 MiB of a 4 MiB limit
    # and this asks for 4 MiB more. Before the fix this succeeded: the extent
    # update added the sectors, the quota check refused them, and nobody was
    # told.
    rc, out = client.execute(fill("B", 4 * MIB, "/mnt/quota/owned.bin",
                                  extra="conv=notrunc,fsync", seek=2, uid=UID_OWNER))
    used, _ = usage()
    held = blocks_bytes(QUOTA + "/owned.bin")
    client.log("quota (2) past the limit: rc=%d, charged %d, file holds %d: %s" %
               (rc, used, held, out.strip()[:120]))
    assert rc != 0, "a write past the hard quota succeeded"
    assert "quota" in out.lower(), \
        "the write failed without saying why - want 'Disk quota exceeded': %s" % out
    assert used <= 4 * MIB, "the owner is over the hard limit: %d bytes" % used
    # The one that matters: what is charged is what the file holds. A write that
    # grows the file and is not charged shows up here as held > used.
    assert held == used, \
        "the owner is charged %d bytes for a file that holds %d" % (used, held)

    # (3) Giving the space back returns the count to zero - exactly. The count
    # that was short in (2), had it been, goes negative here.
    remount()
    client.succeed("rm -f /mnt/quota/owned.bin && sync")
    wait_uncharged("quota (3)")
    no_kernel_complaints("quota (3)")

    # (4) An overwrite at the limit is not refused. The file is exactly the
    # limit, so there is no usage to add: asking the quota for the write's size
    # up front would refuse it for nothing.
    make_owned("full.bin")
    client.succeed(fill("C", 4 * MIB, "/mnt/quota/full.bin", uid=UID_OWNER))
    used, hard = usage()
    assert used == hard * 1024, "the file is not at the limit: %d of %d" % (used, hard * 1024)
    w0, e0 = ds_counter("write"), counter("ds_write_err")
    rc, out = client.execute(fill("D", MIB, "/mnt/quota/full.bin",
                                  extra="conv=notrunc,fsync", uid=UID_OWNER))
    w1, e1 = ds_counter("write"), counter("ds_write_err")
    used2, _ = usage()
    client.log("quota (4) overwrite at the limit: rc=%d, service writes %d -> %d, "
               "errors %d -> %d, charged %d -> %d: %s" %
               (rc, w0, w1, e0, e1, used, used2, out.strip()[:120]))
    assert rc == 0, "an overwrite at the quota limit failed: %s" % out
    assert w1 > w0, "the overwrite did not reach the data service"
    assert e1 == e0, \
        "the data service refused an overwrite that adds no usage (%d errors)" % (e1 - e0)
    assert used2 == used, "an overwrite changed the charge: %d -> %d" % (used, used2)
    want = sha("head -c %d /dev/zero | tr '\\000' 'D'; "
               "head -c %d /dev/zero | tr '\\000' 'C'" % (MIB, 3 * MIB))
    assert sha("cat %s/full.bin" % QUOTA) == want, \
        "the overwrite did not store what was written"
    remount()
    client.succeed("rm -f /mnt/quota/full.bin && sync")
    wait_uncharged("quota (4)")
    no_kernel_complaints("quota (4)")

    # --- ENOSPC --------------------------------------------------------------
    # A file that is already allocated, written through the service...
    client.succeed(fill("O", MIB, "/mnt/full/over.bin"))
    client.succeed("sync")
    # ...and then the filesystem filled to the brim through the MDS (it takes
    # incompressible data to occupy anything, and the service does not take it).
    rc, out = client.execute(
        "timeout 600 dd if=/dev/urandom of=/mnt/full/fill.bin bs=1M 2>&1 | tail -1")
    client.log("filling the filesystem: rc=%d, %s" % (rc, out.strip()[:100]))
    client.succeed("sync || true")

    # (5) Baseline: a write that needs space fails, and says why.
    rc, out = client.execute(fill("N", 4 * MIB, "/mnt/full/new.bin"))
    client.log("enospc (5) a write that needs space: rc=%d: %s" % (rc, out.strip()[:120]))
    assert rc != 0, "a write to a full filesystem succeeded"
    assert "no space" in out.lower(), \
        "the write failed without saying the filesystem was full: %s" % out

    # (6) A write over what is already there succeeds, and it is the data
    # service that takes it: the application's result and the service's own
    # counters both. Without the exception the service refuses it for want of a
    # reservation it does not need, and the write fails ENOSPC.
    w0, e0 = ds_counter("write"), counter("ds_write_err")
    rc, out = client.execute(fill("P", 65536, "/mnt/full/over.bin",
                                  extra="conv=notrunc,fsync"))
    w1, e1 = ds_counter("write"), counter("ds_write_err")
    client.log("enospc (6) overwrite on a full filesystem: rc=%d, service writes "
               "%d -> %d, errors %d -> %d: %s" % (rc, w0, w1, e0, e1, out.strip()[:120]))
    assert rc == 0, "an overwrite of allocated data on a full filesystem failed: %s" % out
    assert w1 > w0, "the overwrite did not reach the data service"
    assert e1 == e0, \
        ("the data service refused an overwrite of data the file already holds "
         "(%d errors): it asked for space it does not need" % (e1 - e0))
    want = sha("head -c 65536 /dev/zero | tr '\\000' 'P'; "
               "head -c %d /dev/zero | tr '\\000' 'O'" % (MIB - 65536))
    assert sha("cat /srv/export/full/over.bin") == want, \
        "the overwrite did not store what was written"
    no_kernel_complaints("enospc (6)")

    # Put it back, and check nothing was left broken.
    client.succeed("rm -f /mnt/full/fill.bin /mnt/full/new.bin")
    client.succeed("sync")
    client.wait_until_succeeds(
        "head -c 1048576 /dev/zero | tr '\\000' 'Z' > /mnt/full/after.bin", timeout=120)

    # --- 512-byte blocks: no layout ------------------------------------------------
    # A filesystem with blocks smaller than a page is not served (gotchas 49): the
    # server declines the layout, the client uses the MDS, and what is written
    # reads back right. What would show the mitigation missing is the data service
    # taking the write - and, on this filesystem, storing a wrong tail.
    lseg0, dsw0, dsr0 = counter("lseg_alloc"), ds_counter("write"), ds_counter("read")
    server.succeed("dmesg -C")
    client.succeed(fill("S", MIB + 1000, "/mnt/small/s.bin"))
    client.succeed("echo 3 > /proc/sys/vm/drop_caches")
    want = sha("head -c %d /dev/zero | tr '\\000' 'S'" % (MIB + 1000))
    assert client.succeed("sha256sum /mnt/small/s.bin").split()[0] == want, \
        "a file written to the 512-byte-block filesystem did not read back right"
    assert sha("cat /srv/export/small/s.bin") == want, "the stored file is wrong"
    dm = server.execute("dmesg | grep -F 'block size is 512'")[1]
    client.log("512-byte blocks: layout segments +%d, service writes +%d, reads +%d; server said: %s" %
               (counter("lseg_alloc") - lseg0, ds_counter("write") - dsw0,
                ds_counter("read") - dsr0, dm.strip()[:160]))
    assert counter("lseg_alloc") == lseg0, \
        "a layout segment was handed out for a filesystem with 512-byte blocks"
    assert ds_counter("write") == dsw0 and ds_counter("read") == dsr0, \
        "the data service took traffic for a filesystem with 512-byte blocks"
    assert "block size is 512" in dm, "the module did not say why no layout was offered"


    # --- a unit ceiling no bio can read: not served, and not written either -----
    # encoded_extent_max above BIO_MAX_VECS pages makes unit_max() 0: no layout is
    # offered, and the contract in encoded_extent.h is that a caller who asks
    # anyway is refused. A client never does, so this forges the requests: a READ,
    # and a WRITE of a unit as large as the filesystem allows whose frame is
    # nearly incompressible (a frame of ~1.9 MiB, more vectors than a bio holds).
    # The service must refuse both with status and leave the file alone, and the
    # same forged call at a filesystem it does serve is the control (so the
    # handle and the frame are not what is being refused).
    def frame_of(plain_len, random_len):
        """A zstd frame, in bcachefs's framing, of random_len random bytes followed
        by zeros up to plain_len, declared content size plain_len; at /tmp/payload."""
        client.succeed("(head -c %d /dev/urandom; head -c %d /dev/zero) > /tmp/plain && "
                       "zstd -q -f -c /tmp/plain > /tmp/frame" %
                       (random_len, plain_len - random_len))
        n = int(client.succeed("stat -c %s /tmp/frame").strip())
        prefix = "".join("\\x%02x" % c for c in struct.pack("<I", n))
        client.succeed("(printf '%s'; cat /tmp/frame) > /tmp/payload" % prefix)
        return n

    def handle_for(path, fsid):
        """The nfsd handle of a file in the export with this fsid, from the handle
        of any file in an fsid-numbered export (the one the client was handed) and
        the file's own fid."""
        base = bytes.fromhex(client.succeed(
            "cat /sys/kernel/debug/pnfs_bcachefs/layout_fh").split("fh ")[-1].strip())
        assert base[2] == 1, "the layout's handle is not an fsid-numbered one: %r" % base
        out = server.succeed("dsforge fid %s" % path)
        ftype = int(out.split("type")[1].split()[0])
        fid = bytes.fromhex(out.split("fid")[1].strip())
        return (base[:2] + bytes([1, ftype]) + struct.pack("<I", fsid) + fid).hex()

    # a handle from a file the client wrote through the layout, for the base
    client.succeed(fill("H", 65536, "/mnt/full/handle.bin"))
    server.succeed("head -c 1048576 /dev/zero | tr '\\000' 'b' > /srv/export/big/big.bin")
    server.succeed("head -c 1048576 /dev/zero | tr '\\000' 'g' > /srv/export/full/good.bin")
    server.succeed("sync")
    fh_big = handle_for("/srv/export/big/big.bin", 4)
    fh_good = handle_for("/srv/export/full/good.bin", 2)
    ENODATA, EINVAL = -61, -22

    def dswrite_status(fh, req_len, unit_len, payload="/tmp/payload"):
        out = client.succeed("dswrite server 2050 %s 0 %d 0 %d 0 2 %s" %
                             (fh, req_len, unit_len, payload)).strip()
        mt = re.search(r"status=(-?\d+)", out)
        assert mt, "dswrite said: %s" % out
        return int(mt.group(1))

    # control: a valid forged write at the filesystem that is served
    frame_of(4096, 100)
    st = dswrite_status(fh_good, 4096, 4096)
    client.log("forged control (served filesystem): status %d" % st)
    assert st == 0, "the control write was refused (status %d): the forgery is the problem" % st

    sha_big = sha("cat /srv/export/big/big.bin")
    server.succeed("dmesg -C")
    n = frame_of(2 * MIB, 2 * MIB - 200000)
    client.log("forged frame: %d bytes of a %d byte unit" % (n, 2 * MIB))
    assert n > MIB, "the frame is not larger than one bio holds (%d)" % n
    st = dswrite_status(fh_big, 2 * MIB, 2 * MIB)
    client.log("forged write to the unserved filesystem: status %d" % st)
    assert st == EINVAL, \
        "a write to a filesystem that is not served was not refused (status %d)" % st
    # smaller frames too: a one-block unit is no more served than a large one
    frame_of(4096, 100)
    st = dswrite_status(fh_big, 4096, 4096)
    assert st == EINVAL, "a small write to the unserved filesystem was not refused (status %d)" % st
    # a READ of the same file is refused, and a read of a served file is not
    out = client.succeed("dsforge -f %s server 2050 read" % fh_big)
    client.log("forged read of the unserved filesystem: %s" % out.strip())
    assert "status=%d" % EINVAL in out, "a read of a filesystem that is not served was not refused: %s" % out
    out = client.succeed("dsforge -f %s server 2050 read" % fh_good)
    assert "status=0" in out, "the control read was refused: %s" % out
    assert sha("cat /srv/export/big/big.bin") == sha_big, "a refused write changed the file"
    no_kernel_complaints("forged write to the unserved filesystem")

    # --- the filesystems' own books ------------------------------------------
    # Nothing above reads them: a data assertion sees bytes, and a quota or
    # i_sectors count that drifted leaves the bytes right. fsck is what checks
    # them, and wants the filesystems offline - a clean shutdown and a boot, not
    # a stopped nfsd (which leaves nfsdcld spinning on a closed pipe and floods
    # the console). -n: look, do not repair, so a finding is a failure.
    client.execute("umount -l /mnt")
    server.shutdown()
    server.start()
    for dev in ("lim-quota", "lim-full", "lim-small", "lim-big"):
        server.wait_until_succeeds("test -e /dev/mapper/%s" % dev, timeout=180)
        rcF, outF = server.execute("bcachefs fsck -n /dev/mapper/%s 2>&1" % dev)
        server.log("fsck %s: rc=%d: %s" % (dev, rcF, outF.strip()[-1200:]))
        assert rcF == 0, \
            "fsck found %s inconsistent (rc=%d): %s" % (dev, rcF, outF.strip()[-600:])
  '';
}
