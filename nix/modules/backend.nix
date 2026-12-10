# What both halves need: the patched kernel - the layout driver is in fs/nfs
# and the data service in fs/nfsd, so a server and a client want the same one -
# and the codec provider module built beside it. The codec is a *provider* for
# both: the server calls into it to read and write the encoded units, and a
# client loads it on demand when a layout names its codec (and needs nothing
# else from bcachefs to mount one).
#
# Both modules import this, so on a host that is both a server and a client it
# is evaluated twice. The module system keeps one module per `key` (that is how
# `imports = [ ./file.nix ]` twice is one module rather than two), so the `key`
# below is what makes the second import this same module instead of a second
# definition of the options: `boot.kernelPackages` has no merge function, and
# two definitions - even two identical `mkDefault` ones - are an error.
{ bcachefsTools }:
{ config, lib, pkgs, ... }:

let
  # THE kernel, from nix/kernel.nix: the same derivation packages.kernel ships
  # and the VM suites boot (the `kernel-identity` flake check holds that).
  pnfs = import ../kernel.nix { inherit pkgs; };

  # Only a host that uses the feature takes the kernel and the module; importing
  # the modules without enabling either half changes nothing. `or false` because
  # this module can be evaluated where only one of the two is imported.
  active = (config.services.pnfsServer.enable or false)
    || (config.services.pnfsClient.enable or false);

  patchedSrc = pkgs.applyPatches {
    name = "bcachefs-tools-encoded-extent";
    src = bcachefsTools.src;
    patches = [ bcachefsTools.patch ];
  };

  bcachefsModule = import ../bcachefs-module.nix {
    inherit pkgs;
    kernel = pnfs.kernel;
    src = patchedSrc;
  };

  # The userspace that matches the module: the fork changes reconcile logic the
  # two share, and with the stock tools `bcachefs fsck` calls the module's
  # reconcile entries incorrect.
  userspace = pkgs.bcachefs-tools.overrideAttrs (_: {
    src = patchedSrc;
    patches = [ ];
  });
in
{
  key = "pnfs/backend";

  config = lib.mkIf active {
    # mkDefault so a host with its own kernel choice can override - but then it
    # must be this patched kernel, which the assertion below says.
    boot.kernelPackages = lib.mkDefault pnfs.linuxPackages;
    boot.extraModulePackages = [ bcachefsModule ];

    # What NixOS' own bcachefs support uses when `boot.supportedFilesystems`
    # has bcachefs (a `fileSystems` entry of that type, or the server module):
    # the mount helper, fsck, udev rules and systemd units come from
    # `boot.bcachefs.package`, and the kernel module from `modulePackage`, which
    # by default is built from *that package's* own `kernelModule` - stock
    # bcachefs, without the backend, and a second bcachefs.ko beside ours. Point
    # both at the fork.
    boot.bcachefs.package = lib.mkDefault userspace;
    boot.bcachefs.modulePackage = lib.mkDefault bcachefsModule;

    # dsprobe answers "is the data service up?" - the one question nfsd's own
    # tools cannot ask, since the service is not registered with rpcbind.
    environment.systemPackages = [ pnfs.dsprobe userspace ];

    assertions = [
      {
        # The layout driver is in the kernel and the module is built against
        # it: a different kernel has neither, or loads the wrong module.
        assertion = config.boot.kernelPackages.kernel.drvPath == pnfs.kernel.drvPath;
        message = "pnfs-encoded-extent: boot.kernelPackages must be the patched kernel (the flake's packages.kernel, nix/kernel.nix mkKernel); the layout driver is in the kernel and the bcachefs module is built against it.";
      }
    ];
  };
}
