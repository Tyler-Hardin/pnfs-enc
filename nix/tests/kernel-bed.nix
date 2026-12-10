# The kernel and the out-of-tree module every bcachefs-backed encoded-extent
# test boots: the layout patch on nixpkgs' kernel with the layout types the
# suites need, and the bcachefs module from the given backend tree, built
# against it.
#
# The kernel is NOT defined here: it is `mkKernel` in nix/kernel.nix, the one
# definition that packages.kernel ships, so the suites that share it share the
# *derivation* with the artifact. Changing the kernel config there changes every
# suite's kernel.
{ pkgs, lib, src, kmsan ? false, lockdep ? false }:

let
  # The kernel is nix/kernel.nix's, not a copy: the default variant is the very
  # derivation packages.kernel ships, so these suites test the artifact. Only
  # the bcachefs-kmsan check passes `kmsan` (a Clang debug rebuild, see
  # kernel.nix); the `kernel-identity` flake check fails if the default drifts.
  # The encoded-lockdep check is the other: the same kernel with the lock
  # validator on (`lockdep`), the module rebuilt against it.
  # btrfs stays a module here (the default), so both backends' codec providers
  # are loaded on demand, one export of each.
  shipped = (import ../kernel.nix { inherit pkgs; }).mkKernel { inherit kmsan lockdep; };
  patchedKernel = shipped.kernel;

  inherit (shipped) linuxPackages;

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
