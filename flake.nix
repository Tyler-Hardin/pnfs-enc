{
  description = "pNFS encoded-extent layout: serve a filesystem's stored compressed extents to clients that decode them - the bcachefs backend";

  inputs = {
    # 6.18 LTS. The kernel patch is generated against this series; see
    # nix/kernel.nix, which refuses to build on anything else. nixos-26.11's
    # default kernel is still 6.18 (6.18.66).
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    # The backend: upstream bcachefs-tools at the commit our fork is based on.
    # nix/patches/bcachefs-tools.patch is the delta, regenerated with
    # dev/mkpatch-tools.sh - the module and the userspace tools are the same
    # source tree, which is why this is a source input rather than a package.
    bcachefs-tools = {
      url = "github:koverstreet/bcachefs-tools?ref=v1.39.7";
      flake = false;
    };
  };

  outputs = { self, nixpkgs, bcachefs-tools }:
    let
      systems = [ "x86_64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));

      # One definition of the patched backend source, and one contract: what
      # every module and check receives as `bcachefsToolsSrc` is this tree, with
      # the patch already applied. Anything that takes the *upstream* source and
      # applies the patch itself would apply it twice.
      patched = pkgs: pkgs.applyPatches {
        name = "bcachefs-tools-encoded-extent-src";
        src = bcachefs-tools.outPath;
        patches = [ ./nix/patches/bcachefs-tools.patch ];
      };

      bcachefsTools = {
        src = bcachefs-tools.outPath;
        patch = ./nix/patches/bcachefs-tools.patch;
      };
    in
    {
      # The server module owns the export; the client module owns the mounts.
      # These take the upstream source and the patch, and apply it themselves,
      # so they need no store path from this flake.
      nixosModules.server = import ./nix/modules/server.nix { inherit bcachefsTools; };
      nixosModules.client = import ./nix/modules/client.nix { inherit bcachefsTools; };

      packages = forAllSystems (pkgs:
        let
          src = patched pkgs;
        in
        rec {
          # Exposed because applying the patch to a fetched upstream release is
          # the packaging's one fragile step: this builds in seconds and says
          # whether it still applies, without a kernel or a module.
          bcachefs-tools-src = src;

          # The userspace tools - mkfs, fsck, `reconcile status` - from the same patched
          # tree as the module. The fork changes reconcile logic that the module and
          # the tools share, so the stock tools call the module's reconcile entries
          # incorrect in fsck. (nixpkgs' own patch is carried by the fork.)
          bcachefs-tools = pkgs.bcachefs-tools.overrideAttrs (_: {
            inherit src;
            patches = [ ];
          });

          kernel = (import ./nix/kernel.nix { inherit pkgs; }).kernel;
          dsprobe = (import ./nix/kernel.nix { inherit pkgs; }).dsprobe;
          bcachefs-module = import ./nix/bcachefs-module.nix {
            inherit pkgs kernel;
            src = src;
          };
          default = kernel;
        });

      # The evidence: two suites that run a server and clients in VMs and check
      # the data path, the failure modes, durability and coherence, plus the
      # module building C-only and with Rust. They boot KVM-accelerated VMs and
      # build a kernel and a bcachefs module, so this is not a fast check -
      # `nix build .#checks.x86_64-linux.bcachefs` is the one that matters.
      checks = forAllSystems (pkgs:
        let
          src = self.packages.${pkgs.stdenv.hostPlatform.system}.bcachefs-tools-src;
          # The bcachefs suite takes the backend source; the btrfs one is the
          # control and takes none.
          bcachefsArgs = { inherit pkgs src; lib = pkgs.lib; profile = "lan";
                           serverThreads = 128; };
          btrfsArgs = { inherit pkgs; lib = pkgs.lib; profile = "lan"; };
          # The bed the deployment is, from nix/tests/profiles.nix. The kernel
          # is the same derivation for every profile, so a profile is another VM
          # run rather than another build.
          gce = { profile = "gce-network-storage"; };

          # The headline suites, defined once: they are checks, and
          # kernel-identity reads the kernel their nodes boot.
          bcachefsSuite = import ./nix/tests/bcachefs.nix bcachefsArgs;
          encodedLimits = import ./nix/tests/encoded-limits.nix { inherit pkgs src; lib = pkgs.lib; };
          encodedMove = import ./nix/tests/encoded-move.nix { inherit pkgs src; lib = pkgs.lib; };
          encodedTls = import ./nix/tests/encoded-tls.nix { inherit pkgs src; lib = pkgs.lib; };
          encodedMmap = import ./nix/tests/encoded-mmap.nix { inherit pkgs src; lib = pkgs.lib; };

          # `<suite>.<node>` -> the kernel that node boots.
          bootedBy = suite: test:
            pkgs.lib.mapAttrs' (node: cfg: pkgs.lib.nameValuePair "${suite}.${node}"
              cfg.boot.kernelPackages.kernel) test.nodes;
        in
        {
          btrfs = import ./nix/tests/btrfs.nix btrfsArgs;
          btrfs-gce-network-storage =
            import ./nix/tests/btrfs.nix (btrfsArgs // gce);
          bcachefs = bcachefsSuite;
          # The same bed with a Clang/KMSAN kernel, so a read of uninitialised
          # memory is reported as "BUG: KMSAN: uninit-value" rather than being
          # left to whatever the stack happened to hold. From-source and slow,
          # so it is its own attribute rather than part of the default check.
          bcachefs-kmsan =
            import ./nix/tests/bcachefs.nix (bcachefsArgs // { kmsan = true; });
          bcachefs-gce-network-storage =
            import ./nix/tests/bcachefs.nix (bcachefsArgs // gce);
          # Not a suite: it checks the emulation the suites lean on. It builds
          # no kernel, so it is the cheap one.
          emulation = import ./nix/tests/emulation-check.nix { inherit pkgs; lib = pkgs.lib; };
          # The backend rather than the layout: three devices, fg + bg +
          # promote with durability=0, and the assertion that a read leaves the
          # data on the promote device. It is here because a promote that is
          # refused is silent - see the file's header.
          promote = import ./nix/tests/promote.nix { inherit pkgs src; lib = pkgs.lib; };
          # The other half of the backend's promote story: with promote_on_write
          # a write leaves a cached copy on the promote target before any read,
          # and without it does not.
          promote-on-write =
            import ./nix/tests/promote-on-write.nix { inherit pkgs src; lib = pkgs.lib; };
          # Not a gate: the numbers for promote_on_write on a bed where fg is
          # shaped like a network-backed SSD and promote is local, so the
          # read-path half of the benefit can be seen.  See the file's header
          # for what the bed can and cannot model.
          promote-bench =
            import ./nix/tests/promote-bench.nix { inherit pkgs src; lib = pkgs.lib; };
          # What an encoded write does at the owner's quota and at a full
          # filesystem: refused past a hard limit, charged what the file holds,
          # and let through over data it already has. Two small filesystems and
          # the bcachefs suite's own kernel, so a boot and not a build.
          encoded-limits = encodedLimits;
          # Every key the data service makes is a whole number of blocks, whatever
          # the shape of the write (aligned, tail at EOF, mid-file, unaligned,
          # truncated and extended, a stale second writer, forged requests), and a
          # mover - reconcile recompressing, evacuating a device - can move and
          # recompress all of them.
          encoded-move = encodedMove;
          # A mount that asked for transport security is not offered the plaintext
          # data service: a TLS mount and a plain one, the same bytes through each.
          encoded-tls = encodedTls;
          # A file whose size ends inside a block, through read(2) and mmap(2), on the
          # client (the data service) and the server: the tail is there and right, the
          # bytes past EOF in the last page are zero, junk stored there never reaches
          # the file, and extending or truncating leaves zeros where zeros belong.
          encoded-mmap = encodedMmap;
          # The client's read path under the kernel's lock validator (PROVE_LOCKING,
          # atomic-sleep and hung-task detection; the `lockdep` variant of
          # nix/kernel.nix, a debug build nothing else boots): fsx through mmap on
          # two clients, a reader faulting through a file the server punches holes
          # in, a sequential mmap reader. Fails on any lockdep report, WARN, BUG or
          # hung task in any machine's dmesg (doc/gotchas.md 53).
          encoded-lockdep =
            import ./nix/tests/encoded-lockdep.nix { inherit pkgs src; lib = pkgs.lib; };
          bcachefs-module-c = import ./nix/checks/bcachefs-module-c.nix { inherit pkgs src; };
          bcachefs-module-rust = import ./nix/checks/bcachefs-module-rust.nix { inherit pkgs src; };

          # The kernel that ships is the kernel that is tested: compares the
          # derivation paths of packages.kernel and of what every node of the
          # headline suites boots, at evaluation time, and fails if any differ.
          # Builds nothing. (The btrfs control and bcachefs-kmsan are
          # deliberate variants - see nix/kernel.nix - and are not compared.)
          kernel-identity = import ./nix/checks/kernel-identity.nix {
            inherit pkgs;
            kernel = self.packages.${pkgs.stdenv.hostPlatform.system}.kernel;
            booted =
              bootedBy "bcachefs" bcachefsSuite
              // bootedBy "encoded-limits" encodedLimits
              // bootedBy "encoded-move" encodedMove
              // bootedBy "encoded-tls" encodedTls
              // bootedBy "encoded-mmap" encodedMmap;
          };

          # The NixOS modules evaluate (server with an export, client with a
          # mount, both, neither) to a toplevel, with the shipped kernel and the
          # fork's userspace. Evaluation only; builds nothing.
          modules-eval = import ./nix/checks/modules-eval.nix {
            inherit pkgs nixpkgs;
            modules = { inherit (self.nixosModules) server client; };
            kernel = self.packages.${pkgs.stdenv.hostPlatform.system}.kernel;
          };
        });
    };
}
