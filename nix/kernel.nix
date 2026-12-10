# The kernel this feature is: 6.18 LTS with the encoded-extent layout patch and
# the options it needs, server and client both on.
#
# The patch is generated against 6.18.66 (`dev/mkpatch.sh`), and it applies to
# the 6.18 series, which is what the check below allows. A kernel minor or major
# bump needs the patch regenerated and the check raised with it - that is the
# one piece of version coupling this feature has.
#
# THIS IS THE ONLY DEFINITION of the patched kernel. packages.kernel ships it,
# nix/modules/backend.nix gives it to NixOS hosts, and every VM suite boots it:
# nix/tests/kernel-bed.nix (bcachefs, encoded-limits, encoded-move, encoded-tls),
# promote*, the module checks. A second copy that drifted by one option would be
# a kernel that ships untested, so the flake check `kernel-identity` compares
# their derivation paths at evaluation time and fails if they differ.
#
# `mkKernel` takes the variants that must differ, each for a stated reason, and
# the DEFAULT (no arguments) is what ships. Nothing a headline suite boots uses
# a non-default variant:
#
#   btrfsBuiltin  the btrfs *control* suite (nix/tests/btrfs.nix) builds btrfs in
#                 (=y) rather than as a module, so the control's codec provider
#                 is registered at boot, as the suite was written. The shipped
#                 kernel keeps btrfs a module like nixpkgs' - an ordinary
#                 distribution kernel has no reason to link it in. Not the
#                 shipped kernel, and the one suite that runs it is the control.
#   kmsan         a Clang/KMSAN debug build (the `bcachefs-kmsan` check). It
#                 finds reads of uninitialised memory in the code under test,
#                 is not a boot option or a patch - NixOS' kernels are GCC
#                 builds and KMSAN instrumentation exists only in Clang - so it
#                 is a from-source rebuild with a different compiler. It roughly
#                 doubles memory use, slows the machine a lot, and is mutually
#                 exclusive with KASAN, KCSAN and PREEMPT_RT. Debug only.
#   lockdep       a GCC build with the lock validator (PROVE_LOCKING), atomic-
#                 sleep and hung-task detection, for the `encoded-lockdep` check:
#                 a lock-order or recursion bug in the client is a splat in dmesg
#                 here and a rare deadlock anywhere else (doc/gotchas.md 53). It
#                 is slower and bigger than the shipped kernel, and the one
#                 suite that boots it asserts nothing about speed. Debug only.
#
# The compiler cache (dev/ccache.nix) is opt-in through PNFS_CCACHE and is part
# of the one definition: unset - the default, and what flake evaluation sees -
# it adds nothing, so the derivation is the uncached one; set, every variant
# compiles through it, shipped and tested alike.
{ pkgs }:

let
  inherit (pkgs) lib;

  ccache = import ../dev/ccache.nix { inherit pkgs lib; };

  mkKernel = { btrfsBuiltin ? false, kmsan ? false, lockdep ? false }:
    let
      kmsanConfig = lib.optionalAttrs kmsan {
        KMSAN = lib.kernel.yes;
        KMSAN_CHECK_PARAM_RETVAL = lib.kernel.yes;
        DEBUG_KERNEL = lib.kernel.yes;
        # Kconfig gives KMSAN "depends on !KASAN && !KCSAN && !PREEMPT_RT".
        KASAN = lib.mkForce lib.kernel.no;
        KCSAN = lib.mkForce lib.kernel.no;
        PREEMPT_RT = lib.mkForce lib.kernel.no;
        # KMSAN inflates stack frames, and the kernel's -Werror turns
        # -Wframe-larger-than into a build failure all over drivers/. The
        # warnings do not matter on a bed that boots headless on a serial
        # console.
        WERROR = lib.mkForce lib.kernel.no;
        # objtool cannot unwind vmwgfx's hand-written assembly once KMSAN
        # instruments it ("unknown CFA base reg 0"), and the bed never runs it.
        DRM_VMWGFX = lib.mkForce lib.kernel.no;
        # KFENCE samples ordinary allocations into guarded pages and flips their
        # page-table bits; KMSAN does not track those bits' shadow, so every
        # kfree() of a sampled object reports "uninit-value in kfence_protect_page"
        # (the origin chain ends in native_set_pte <- kfence_unprotect, never in the
        # code that freed). 245 of 395 reports in one run were that, all naming
        # bch2_encoded_extent_write only because it is the busiest allocator on the
        # server, and the check's rule - fail on a report naming this code - could
        # not tell them from a real one. KFENCE is a sampling bug-finder KMSAN
        # already out-reports.
        KFENCE = lib.mkForce lib.kernel.no;
      };

      # The validator and the checks that turn a latent bug into a report. Every
      # option is one nixpkgs' common config does not already force on, so the
      # default kernel is untouched (kernel-identity compares it with what ships).
      lockdepConfig = lib.optionalAttrs lockdep (with lib.kernel; {
        DEBUG_KERNEL = yes;
        PROVE_LOCKING = yes;
        LOCKDEP = yes;
        DEBUG_ATOMIC_SLEEP = yes;
        DEBUG_MUTEXES = yes;
        DEBUG_RWSEMS = yes;
        DEBUG_SPINLOCK = yes;
        PROVE_RCU = yes;
        DETECT_HUNG_TASK = yes;
        DEFAULT_HUNG_TASK_TIMEOUT = freeform "60";
        # The validator's tables are sized for a small kernel; the layout, nfsd
        # and bcachefs together overflow the defaults, and lockdep then switches
        # itself off ("BUG: MAX_LOCKDEP_ENTRIES too low") - a silent loss of
        # coverage the test greps for.
        LOCKDEP_BITS = freeform "18";
        LOCKDEP_CHAINS_BITS = freeform "19";
        LOCKDEP_STACK_TRACE_BITS = freeform "21";
        LOCKDEP_STACK_TRACE_HASH_BITS = freeform "15";
        LOCKDEP_CIRCULAR_QUEUE_BITS = freeform "13";
        # -Werror turns a debug option's frame-size warnings into build failures.
        WERROR = lib.mkForce no;
      });

      patched = pkgs.linuxPackages.kernel.override (ccache.override // {
        kernelPatches = [
          {
            name = "pnfs-bcachefs-layout";
            patch = ./patches/pnfs-layout-6.18.patch;
          }
        ];

        # mkForce: the kernel config here is a module system, and the common
        # config already sets some of these (NFS_FS to a module, for one);
        # redefining one is a conflict, not an override.
        structuredExtraConfig = with lib.kernel; {
          # Client: NFSv4.1 with the encoded-extent layout driver. The stock
          # layout drivers stay as the config has them (PNFS_FILE_LAYOUT and
          # PNFS_FLEXFILE_LAYOUT are not overridable): which one a client uses
          # is decided by what the *server* advertises, and the server below
          # advertises only ours.
          NFS_FS = lib.mkForce yes;
          NFS_V4 = lib.mkForce yes;
          NFS_V4_1 = lib.mkForce yes;
          PNFS_BCACHEFS_LAYOUT = lib.mkForce yes;

          # Server: nfsd with the same layout type and the data service it needs.
          NFSD = lib.mkForce yes;
          NFSD_V4 = lib.mkForce yes;
          NFSD_PNFS = lib.mkForce yes;
          NFSD_ENCODED_DS = lib.mkForce yes;
          NFSD_BCACHEFS_LAYOUT = lib.mkForce yes;

          # The other pNFS server layout types are off, and that is deliberate:
          # a client offered two layout types for one export may not choose
          # ours, and a bcachefs filesystem on a real device can look like a
          # candidate for the block and SCSI types. If you export pNFS
          # filesystems that need them, build a kernel without this block and
          # pass the layout type explicitly.
          NFSD_BLOCKLAYOUT = lib.mkForce no;
          NFSD_SCSILAYOUT = lib.mkForce no;
          NFSD_FLEXFILELAYOUT = lib.mkForce no;

          # btrfs is the control backend. A module, so its codec is a provider
          # loaded on demand like any other and both backends can be present at
          # once (the option cannot be disabled outright - BTRFS_FS_POSIX_ACL
          # then becomes an "unused option" to kconfig); built in only for the
          # control suite, which registers the codec at boot.
          BTRFS_FS = lib.mkForce (if btrfsBuiltin then yes else module);

          # TLS (xprtsec=) needs nothing here: nixpkgs sets TLS=m, and
          # NET_HANDSHAKE (net/Kconfig) is `default y` whenever SUNRPC is on.
          # That is how the encoded-tls suite boots this kernel unchanged.
        } // kmsanConfig // lockdepConfig;
      } // lib.optionalAttrs kmsan {
        # nixpkgs' shared kernel config still lists options only GCC accepts,
        # and KMSAN turns off several hand-written assembly crypto drivers; the
        # config stage fails on those rather than ignoring them.
        stdenv = pkgs.llvmPackages.stdenv;
        ignoreConfigErrors = true;
        # No explicit CC=/LD= here. nixpkgs takes the compiler from stdenv.cc,
        # and the clang it gets that way is nix's wrapped one; naming the
        # compiler in make flags as well collides with that wrapper, which
        # passes -nostdlibinc and has clang reject it under -Werror.
      });
    in
    {
      kernel = patched;
      linuxPackages = pkgs.linuxPackagesFor patched;

      # Where the patch and the kernel package come from, for the modules' messages.
      version = patched.version;
    }
    // lib.throwIfNot (lib.hasPrefix "6.18." patched.version)
      "pnfs-encoded-extent: the kernel patch is generated for 6.18 (currently ${patched.version}). Regenerate it with dev/mkpatch.sh, or pin nixpkgs to a 6.18 release."
      { };
in
{
  inherit mkKernel;
  dsprobe = pkgs.callPackage ./dsprobe.nix { };
}
# The default variant, which is what ships: `(import ./kernel.nix { inherit pkgs; }).kernel`.
// mkKernel { }
