# A mount that asked for transport security is not offered the data service.
#
# The data service has no TLS of its own: it listens on its own port and its
# RPC client is created without any transport security. A layout is what tells
# a client where the service is, so a mount with xprtsec=tls or mtls that was
# handed one would send its file data over a plaintext side channel, next to a
# metadata connection the administrator had made encrypted. The layout already
# declines what the service cannot authenticate (anything but AUTH_UNIX, so
# sec=krb5 behaves as ordinary NFS); a LAYOUTGET that arrives over a TLS session
# is declined the same way, and the mount's I/O stays on the TLS connection.
#
# TLS here is server-authenticated TLS (xprtsec=tls), not mutual: what is being
# tested is "this transport is a TLS session", which is what the server's check
# keys on, and mtls adds only a client identity the check never looks at (and, as
# the first attempt found, a peer-authentication step of its own to get right).
#
# Two exports of two bcachefs filesystems, one mounted plain and one with
# xprtsec=tls, the same file written and read through each:
#
#  - the plain mount is the control. It is handed a layout and its data goes
#    through the data service, which is what makes "the TLS mount's did not" a
#    statement about the TLS and not about the bed.
#  - the TLS mount reads and writes the right bytes, through nfsd - the server's
#    own I/O counters show the bytes - while the data service's counters do not
#    move and the client allocates no layout segment.
#
# The certificates and the tlshd service are the ones nixpkgs' own tlshd test
# uses (nixos/tests/tlshd.nix): a throwaway CA, a server certificate and a
# client certificate, built at evaluation time.
#
#   nix build .#checks.x86_64-linux.encoded-tls -L

{ pkgs, lib, src ? ../../bcachefs-tools }:

let
  kernelBed = import ./kernel-bed.nix { inherit pkgs lib src; };
  inherit (kernelBed) linuxPackages bcachefsModule;

  runWithOpenSSL = name: cmd: pkgs.runCommand name { buildInputs = [ pkgs.openssl ]; } cmd;

  caKey = runWithOpenSSL "ca.key" "openssl ecparam -name prime256v1 -genkey -noout -out $out";
  caCert = runWithOpenSSL "ca.crt" ''
    openssl req -new -x509 -sha256 -key ${caKey} -out $out -subj "/CN=Test CA" -days 36500
  '';

  serverKey = runWithOpenSSL "server.key" "openssl ecparam -name prime256v1 -genkey -noout -out $out";
  serverCert = runWithOpenSSL "server.crt" ''
    openssl req -new -sha256 -key ${serverKey} -out server.csr -subj "/CN=server"
    openssl x509 -req -in server.csr -CA ${caCert} -CAkey ${caKey} \
      -CAcreateserial -out $out -days 36500 -sha256
  '';

  clientKey = runWithOpenSSL "client.key" "openssl ecparam -name prime256v1 -genkey -noout -out $out";
  clientCert = runWithOpenSSL "client.crt" ''
    openssl req -new -sha256 -key ${clientKey} -out client.csr -subj "/CN=client"
    openssl x509 -req -in client.csr -CA ${caCert} -CAkey ${caKey} \
      -CAcreateserial -out $out -days 36500 -sha256
  '';

  common = { ... }: {
    imports = [ ./emulation.nix ];

    boot.kernelPackages = linuxPackages;
    # The client needs the module too, though only as the codec's provider.
    boot.extraModulePackages = [ bcachefsModule ];

    environment.systemPackages = [ pkgs.nfs-utils pkgs.bcachefs-tools ];
    networking.firewall.enable = false;

    virtualisation.cores = 4;
    virtualisation.memorySize = 4096;
  };

  # tlshd refuses key and certificate files whose modes are not 600 and 644
  # ("expected mode 644"), and a file in the Nix store is 444 - so they are
  # installed as copies, which is what `mode` on an etc entry makes.
  tlsFiles = lib.mapAttrs' (name: v: lib.nameValuePair "tlshd/${name}" ({ source = v.source; mode = v.mode; })) {
    "server.crt" = { source = serverCert; mode = "0644"; };
    "server.key" = { source = serverKey; mode = "0600"; };
    "client.crt" = { source = clientCert; mode = "0644"; };
    "client.key" = { source = clientKey; mode = "0600"; };
    "ca.crt" = { source = caCert; mode = "0644"; };
  };

  # The service runs tlshd as a DynamicUser, which cannot read a root-owned 0600
  # key and cannot be chowned to (it has no name to chown to). Run it as root
  # here, so the key files can have the modes tlshd insists on.
  tlshdAsRoot = {
    DynamicUser = lib.mkForce false;
    User = lib.mkForce "root";
  };

  exportOpts = "rw,insecure,no_subtree_check,pnfs,no_root_squash";
in
pkgs.testers.nixosTest {
  name = "pnfs-bcachefs-encoded-tls";
  globalTimeout = 1800;

  nodes = {
    server = { pkgs, ... }: {
      imports = [ common ];
      boot.kernelModules = [ "bcachefs" ];
      environment.etc = tlsFiles;
      systemd.services.tlshd.serviceConfig = tlshdAsRoot;

      system.services.tlshd = {
        imports = [ pkgs.ktls-utils.services.default ];
        tlshd.settings."authenticate.server" = {
          "x509.certificate" = "/etc/tlshd/server.crt";
          "x509.private_key" = "/etc/tlshd/server.key";
          "x509.truststore" = "/etc/tlshd/ca.crt";
        };
      };

      systemd.tmpfiles.rules = [ "d /srv/export 0777 root root -" ];

      virtualisation.testEmulation.disks = {
        tls-plain = { size = 256; };
        tls-tls = { size = 256; };
      };

      services.nfs.server.enable = true;
      # The pseudo-root has to admit every transport the exports below do: a
      # mount reaches its export through it.
      services.nfs.server.exports = ''
        /srv/export *(rw,fsid=0,insecure,no_subtree_check,crossmnt,pnfs,no_root_squash,xprtsec=none:tls:mtls)
        /srv/export/plain *(${exportOpts},fsid=1)
        /srv/export/tls *(${exportOpts},fsid=2,xprtsec=tls)
      '';
    };

    # The control: a client that mounts the plain export. A second machine, because
    # one client cannot be both: mounts to one server share a client - and so a
    # connection - whatever options the second asked for (a plain mount made after
    # the TLS one came up as xprtsec=tls, and one made before it had the TLS mount
    # refused for riding its plaintext connection), and NFSv4.1 trunking detection
    # merges clients that reach the server under any address.
    plainclient = { ... }: {
      imports = [ common ];
    };

    client = { pkgs, ... }: {
      imports = [ common ];
      environment.etc = tlsFiles;
      systemd.services.tlshd.serviceConfig = tlshdAsRoot;

      system.services.tlshd = {
        imports = [ pkgs.ktls-utils.services.default ];
        # Anonymous: the server is authenticated and the client is not, which is what
        # `xprtsec=tls` means. A client that presents a certificate is a mutually
        # authenticated session, which nfsd treats as a different policy (mtls) and
        # an `xprtsec=tls` export refuses with WRONGSEC.
        tlshd.settings."authenticate.client" = {
          "x509.truststore" = "/etc/tlshd/ca.crt";
        };
      };
    };
  };

  testScript = ''
    import shlex
    import time

    MIB = 1048576
    # What a fall-back to nfsd costs when the layout is declined properly: well
    # under a second here. A decline the client does not take as final is retried
    # with a growing delay, and a 1 MiB write then takes minutes - so the bound is
    # what catches the wrong status, not just the wrong bytes.
    FAST = 30

    def counter(m, name):
        return int(m.succeed("cat /sys/kernel/debug/pnfs_bcachefs/%s" % name))

    def ds_counter(name):
        # The service's debugfs directory appears when it starts, which is the
        # first layout a client is handed - so before any there is no counter,
        # and no traffic yet is a zero.
        rc, out = server.execute("cat /sys/kernel/debug/encoded_ds/%s" % name)
        return int(out) if rc == 0 else 0

    def nfsd_io():
        """Bytes nfsd itself has read and written (the MDS path), from the
        `io` line of /proc/net/rpc/nfsd."""
        out = server.succeed("awk '/^io /{print $2, $3}' /proc/net/rpc/nfsd").split()
        return int(out[0]), int(out[1])

    def sha(m, cmd):
        return m.succeed("(%s) | sha256sum" % cmd).split()[0]

    def bounded(m, cmd, what, deadline=FAST * 2):
        """Run CMD on M with a deadline enforced *here*, and return (seconds, output).

        Not `timeout` in the shell: the driver runs a machine's commands through
        one persistent shell, so a command stuck in a hard NFS wait blocks the shell
        that would be used to kill it - and the test then waits for the driver's
        global timeout (30 minutes) and says nothing. The work goes to the
        background and this polls for it, so a stall is a failure with a message.
        """
        tag = "/tmp/bounded_%d" % int(time.time() * 1000)
        script, outf, rcf = tag + ".sh", tag + ".out", tag + ".rc"
        # The command goes in a script file, so it needs no quoting on the way in.
        m.succeed("printf '%%s\\n' %s > %s" % (shlex.quote(cmd), script))
        m.execute("nohup sh -c 'sh %s > %s 2>&1; echo $? > %s' >/dev/null 2>&1 &" %
                  (script, outf, rcf))
        t0 = time.time()
        while time.time() - t0 < deadline:
            rc, out = m.execute("cat %s 2>/dev/null" % rcf)
            if rc == 0 and out.strip() != "":
                took = time.time() - t0
                rc2, body = m.execute("cat %s" % outf)
                assert out.strip() == "0", "%s failed (rc=%s): %s" % (what, out.strip(), body.strip()[-300:])
                return took, body
            time.sleep(0.5)
        # Say what the client is doing: a stalled TLS mount is one retrying a
        # LAYOUTGET it was told to try later for, and the counter shows it.
        m.log("%s still running after %d s; layout counters: %s" % (what, deadline, m.execute(
            "grep -H . /sys/kernel/debug/pnfs_bcachefs/lseg_alloc "
            "/sys/kernel/debug/pnfs_bcachefs/layoutget* 2>&1 | head" )[1]))
        assert False, ("%s took over %d s. The mount fell back to nfsd, if at all, "
                       "slowly: the client is retrying a layout it was told to try later "
                       "for, rather than going in-band." % (what, deadline))

    def through(m, mnt, name, char):
        """Write MIB of CHAR to MNT/NAME from machine M and read it back from a
        cold cache; returns what moved where. The service's and nfsd's counters
        are the server's, and only one client is ever running, so what moved is
        what that client moved."""
        before = dict(
            ds_w=ds_counter("write"), ds_r=ds_counter("read"),
            lseg=counter(m, "lseg_alloc"), io=nfsd_io())
        t_write, _ = bounded(
            m, "head -c %d /dev/zero | tr '\\000' '%s' | dd of=%s/%s bs=1M iflag=fullblock "
               "conv=fsync status=none" % (MIB, char, mnt, name), "writing %s/%s" % (mnt, name))
        m.succeed("echo 3 > /proc/sys/vm/drop_caches")
        t_read, body = bounded(m, "sha256sum %s/%s" % (mnt, name), "reading %s/%s" % (mnt, name))
        got = body.split()[0]
        want = sha(m, "head -c %d /dev/zero | tr '\\000' '%s'" % (MIB, char))
        assert got == want, "%s/%s read back wrong" % (mnt, name)
        after = dict(
            ds_w=ds_counter("write"), ds_r=ds_counter("read"),
            lseg=counter(m, "lseg_alloc"), io=nfsd_io())
        return dict(
            ds_writes=after["ds_w"] - before["ds_w"],
            ds_reads=after["ds_r"] - before["ds_r"],
            lsegs=after["lseg"] - before["lseg"],
            nfsd_read=after["io"][0] - before["io"][0],
            nfsd_written=after["io"][1] - before["io"][1],
            write_s=round(t_write, 1), read_s=round(t_read, 1))

    start_all()
    client.wait_until_succeeds("ping -c1 -w1 server", timeout=120)
    plainclient.wait_until_succeeds("ping -c1 -w1 server", timeout=120)
    server.wait_for_unit("tlshd.service")
    client.wait_for_unit("tlshd.service")

    # Pinned: format takes the block size from the device, and a small one gets
    # 512 where a deployment's gets 4096.
    for name in ("plain", "tls"):
        server.succeed("mkfs.bcachefs -f -L %s --block_size=4096 --replicas=1 "
                       "--compression=zstd /dev/mapper/tls-%s" % (name, name))
        server.succeed("mkdir -p /srv/export/%s" % name)
        server.succeed("mount -t bcachefs /dev/mapper/tls-%s /srv/export/%s" % (name, name))
        server.succeed("chmod 0777 /srv/export/%s" % name)
    server.succeed("systemctl restart nfs-server.service")
    server.wait_for_unit("nfs-server.service")
    server.succeed("exportfs -v")

    client.succeed("mkdir -p /mnt/plain /mnt/tls")
    rc, out = client.execute(
        "timeout 60 mount -v -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy,xprtsec=tls "
        "server:/tls /mnt/tls 2>&1")
    client.log("TLS mount: rc=%d: %s" % (rc, out.strip()[-1500:]))
    if rc != 0:
        # What decided it, from both ends: the exports as applied and the
        # server's view of the connection.
        server.log("exportfs -v:\n" + server.execute("exportfs -v 2>&1")[1])
        server.log("clients:\n" + server.execute(
            "cat /proc/fs/nfsd/clients/*/info 2>&1 | head -20")[1])
        for m in (server, client):
            m.log("tlshd journal:\n" + m.execute(
                "journalctl -u tlshd.service --no-pager 2>&1 | "
                "grep -E 'Handshake|error|failed|denied|expected' | tail -10")[1])
    assert rc == 0, "the TLS mount failed: %s" % out.strip()[-300:]
    plainclient.succeed("mkdir -p /mnt/plain")
    plainclient.wait_until_succeeds(
        "mount -t nfs4 -o vers=4.1,timeo=20,retrans=2,write=lazy server:/plain /mnt/plain",
        timeout=120)
    for m in (server, client, plainclient):
        m.succeed("mountpoint -q /sys/kernel/debug || mount -t debugfs none /sys/kernel/debug")
    client.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")
    plainclient.succeed("test -d /sys/kernel/debug/pnfs_bcachefs")

    # The setup has to be what the arms assume, or they say nothing: the second
    # mount really is a TLS one, and a handshake really happened for it.
    tls_mount = client.succeed("grep ' /mnt/tls ' /proc/mounts").strip()
    plain_mount = plainclient.succeed("grep ' /mnt/plain ' /proc/mounts").strip()
    client.log("mounts:\n  %s\n  %s" % (tls_mount, plain_mount))
    assert "xprtsec=tls" in tls_mount, "the TLS mount is not one"
    assert "xprtsec=" not in plain_mount or "xprtsec=none" in plain_mount, \
        "the control mount asked for transport security"
    # Proof that a TLS session was really established for it, from the kernel's
    # own count of the software-TLS sessions it has set up (a handshake that the
    # daemon performed and the kernel never took would not show here), and not from
    # a daemon's log, whose verbosity is a setting.
    def tls_sessions(m):
        out = m.succeed("cat /proc/net/tls_stat")
        m.log("tls_stat:\n" + out)
        return dict((l.split()[0], int(l.split()[1])) for l in out.splitlines() if l.strip())
    for name, m in (("client", client), ("server", server)):
        st = tls_sessions(m)
        assert st.get("TlsTxSw", 0) > 0 and st.get("TlsRxSw", 0) > 0, \
            "%s: the kernel set up no TLS session for the TLS mount: %s" % (name, st)

    # --- the control: a plain mount is handed the layout -----------------------
    plain = through(plainclient, "/mnt/plain", "p.bin", "P")
    client.log("plain mount: %s" % plain)
    assert plain["lsegs"] > 0, "the plain mount was never handed a layout segment, so the bed does not offer one"
    assert plain["ds_writes"] > 0 and plain["ds_reads"] > 0, \
        "the plain mount's data did not go through the data service: %s" % plain

    # --- the TLS mount: right bytes, over nfsd, not through the data service ----
    tls = through(client, "/mnt/tls", "t.bin", "T")
    client.log("tls mount: %s" % tls)
    assert tls["nfsd_written"] >= MIB and tls["nfsd_read"] >= MIB, \
        "the TLS mount's bytes did not go through nfsd (written %d, read %d)" % (
            tls["nfsd_written"], tls["nfsd_read"])
    assert tls["write_s"] < FAST and tls["read_s"] < FAST, \
        ("the TLS mount's I/O fell back to nfsd, but slowly - %.1f s to write 1 MiB and "
         "%.1f s to read it. The client is retrying a layout it was told to try later "
         "for, rather than going in-band" % (tls["write_s"], tls["read_s"]))
    assert tls["lsegs"] == 0, \
        "the TLS mount was handed %d layout segment(s) - the data service is plaintext" % tls["lsegs"]
    assert tls["ds_writes"] == 0 and tls["ds_reads"] == 0, \
        ("the TLS mount's file data went to the plaintext data service "
         "(%d writes, %d reads)" % (tls["ds_writes"], tls["ds_reads"]))

    # What is on disk is what was written, through either.
    assert sha(server, "cat /srv/export/tls/t.bin") == \
        sha(server, "head -c %d /dev/zero | tr '\\000' 'T'" % MIB), "t.bin is not what was written"
  '';
}
