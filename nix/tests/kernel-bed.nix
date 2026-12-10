# The kernel and the out-of-tree module every bcachefs-backed encoded-extent
# test boots: the layout patch on nixpkgs' kernel with the layout types the
# suites need, and the bcachefs module from the given backend tree, built
# against it.
#
# One definition, so that the suites that share it share the *derivations* - a
# second copy that drifted by one option would be a second kernel build, twenty
# minutes of it, for no reason anyone would see. Changing anything here changes
# every suite's kernel.
#
# KMSAN instrumentation exists only in Clang, so the `kmsan` variant is a
# from-source rebuild with a different compiler rather than a boot option or a
# kernel patch.
{ pkgs, lib, src, kmsan ? false }:

let
  ccache = import ../../dev/ccache.nix { inherit pkgs lib; };

  # KMSAN instrumentation exists only in Clang, so this is a from-source
  # rebuild with a different compiler rather than a boot option or a kernel
  # patch. It roughly doubles memory use, is slow, and is mutually exclusive
  # with KASAN, KCSAN and PREEMPT_RT.
  kmsanConfig = lib.optionalAttrs kmsan {
    KMSAN = lib.kernel.yes;
    KMSAN_CHECK_PARAM_RETVAL = lib.kernel.yes;
    DEBUG_KERNEL = lib.kernel.yes;
    # Kconfig gives it "depends on !KASAN && !KCSAN && !PREEMPT_RT".
    KASAN = lib.mkForce lib.kernel.no;
    KCSAN = lib.mkForce lib.kernel.no;
    PREEMPT_RT = lib.mkForce lib.kernel.no;
    # KMSAN inflates stack frames, and the kernel's -Werror turns
    # -Wframe-larger-than into a build failure all over drivers/. The warnings
    # do not matter on this bed, which boots headless on a serial console.
    WERROR = lib.mkForce lib.kernel.no;
    # objtool cannot unwind vmwgfx's hand-written assembly once KMSAN
    # instruments it ("unknown CFA base reg 0"), and this bed never runs it.
    DRM_VMWGFX = lib.mkForce lib.kernel.no;
  };

  patchedKernel = pkgs.linuxPackages.kernel.override (ccache.override // {
    kernelPatches = [
      {
        name = "pnfs-bcachefs-layout";
        patch = ../patches/pnfs-layout-6.18.patch;
      }
    ];

    structuredExtraConfig = (with lib.kernel; {
      # Server: nfsd with the bcachefs layout type and nothing else.
      NFSD = lib.mkForce yes;
      NFSD_V4 = lib.mkForce yes;
      NFSD_PNFS = lib.mkForce yes;
      NFSD_ENCODED_DS = lib.mkForce yes;
      NFSD_BCACHEFS_LAYOUT = lib.mkForce yes;
      NFSD_BLOCKLAYOUT = lib.mkForce no;
      NFSD_SCSILAYOUT = lib.mkForce no;
      NFSD_FLEXFILELAYOUT = lib.mkForce no;

      # Client: NFSv4 with the bcachefs layout driver.
      NFS_FS = lib.mkForce yes;
      NFS_V4 = lib.mkForce yes;
      PNFS_BCACHEFS_LAYOUT = lib.mkForce yes;

      # btrfs is a module rather than built in, so its codec is a provider the
      # client loads on demand like any other: both backends are loaded at once
      # here, one export of each, which is what a per-filesystem codec table is
      # for (the option cannot be disabled outright - BTRFS_FS_POSIX_ACL then
      # becomes an "unused option" to kconfig).
      BTRFS_FS = lib.mkForce (lib.kernel.module);
    }) // kmsanConfig;
  } // lib.optionalAttrs kmsan {
    # nixpkgs' shared kernel config still lists options only GCC accepts, and
    # KMSAN turns off several hand-written assembly crypto drivers; the config
    # stage fails on those rather than ignoring them.
    stdenv = pkgs.llvmPackages.stdenv;
    ignoreConfigErrors = true;
    # No explicit CC=/LD= here. nixpkgs takes the compiler from stdenv.cc, and
    # the clang it gets that way is nix's wrapped one; naming the compiler in
    # make flags as well collides with that wrapper, which passes -nostdlibinc
    # and has clang reject it under -Werror.
  });

  linuxPackages = pkgs.linuxPackagesFor patchedKernel;

  # The bcachefs module from this checkout, against the patched kernel, with
  # Rust on (the module the test would ship).
  bcachefsModule = import ../bcachefs-module.nix {
    inherit pkgs lib;
    kernel = patchedKernel;
    src = src;
    rust = true;
  };

  # The userspace that goes with that module: mkfs, fsck, `reconcile status`. It
  # has to come from the same patched tree. The reconcile logic is shared between
  # the module and the tools, and the fork changes it (a key that is not whole
  # blocks is not recompressed), so the stock tools disagree with the module about
  # what a reconcile entry should say and `fsck` calls the module's entries wrong.
  # nixpkgs' own patch for linux-headers 7.3 is upstream commit adef3bf68, which
  # the fork carries, so it is not applied twice.
  bcachefsTools = pkgs.bcachefs-tools.overrideAttrs (_: {
    inherit src;
    patches = [ ];
  });
in
{ inherit patchedKernel linuxPackages bcachefsModule bcachefsTools; }
