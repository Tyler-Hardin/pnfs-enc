# The NixOS modules evaluate, and say what they should.
#
# Nothing else evaluates `nixosModules.server` or `.client`. This builds three
# `nixosSystem`s - both modules imported but not enabled, the server enabled
# with an export (and a bcachefs mount), and the client enabled with a mount -
# and forces `system.build.toplevel.drvPath` of each, so an option that does not
# exist, a conflicting definition or a failed assertion is an evaluation error
# and fails this check. It builds no kernel: it is cheap.
#
# It also asserts what the modules are for, at evaluation time:
#   - every system's kernel is exactly `packages.kernel` (the shipped one);
#   - a bcachefs mount on the server uses the fork's userspace and module, not
#     nixpkgs' stock bcachefs-tools;
#   - importing the modules without enabling them leaves the host's kernel alone.
#
# @nixpkgs      the flake input; @modules  { server, client }; @kernel  packages.kernel
{ pkgs, nixpkgs, modules, kernel }:

let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;

  # A minimal bootable host. `fileSystems."/"` and a boot loader stub, because
  # toplevel asserts on both.
  base = { ... }: {
    imports = [ modules.server modules.client ];
    boot.loader.grub.enable = false;
    fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
    system.stateVersion = "26.11";
  };

  mk = extra: nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [ base extra ];
  };

  variants = {
    # Both modules imported, neither enabled: the stock kernel, no fork.
    inert = mk { };

    # The server, with an export, on a bcachefs filesystem mounted through
    # fileSystems - the case where NixOS' own bcachefs support kicks in.
    server = mk {
      services.pnfsServer = {
        enable = true;
        export = "/srv/export";
        clients = [ "10.0.0.0/24" ];
        threads = 32;
      };
      fileSystems."/srv/export" = {
        device = "/dev/vdb";
        fsType = "bcachefs";
      };
    };

    # The server with the export mounted by hand (no fileSystems entry).
    server-nomount = mk {
      services.pnfsServer.enable = true;
    };

    # The client, with a mount.
    client = mk {
      services.pnfsClient = {
        enable = true;
        mounts."/mnt/data" = { server = "fileserver"; };
      };
    };

    # Both halves on one host: the shared backend module is one module, not two
    # conflicting definitions of boot.kernelPackages.
    both = mk {
      services.pnfsServer.enable = true;
      services.pnfsClient = {
        enable = true;
        mounts."/mnt/data" = { server = "fileserver"; options = [ "ro" ]; };
      };
    };
  };

  drv = c: builtins.unsafeDiscardStringContext c.config.system.build.toplevel.drvPath;
  kdrv = c: builtins.unsafeDiscardStringContext c.config.boot.kernelPackages.kernel.drvPath;
  shipped = builtins.unsafeDiscardStringContext kernel.drvPath;

  expect = what: ok: if ok then true else throw "modules-eval: ${what}";

  checked = name: c:
    let
      cfg = c.config;
      active = name != "inert";
      stockTools = pkgs.bcachefs-tools;
      isFork = p: p != stockTools && (builtins.unsafeDiscardStringContext p.drvPath)
        != builtins.unsafeDiscardStringContext stockTools.drvPath;
    in
    builtins.deepSeq [
      (expect "${name}: boot kernel ${kdrv c} is ${if active then "not" else "unexpectedly"} packages.kernel"
        ((kdrv c == shipped) == active))
      (expect "${name}: a server must have boot.supportedFilesystems.bcachefs on"
        (!(lib.hasPrefix "server" name) || (cfg.boot.supportedFilesystems.bcachefs or false)))
      (expect "${name}: boot.bcachefs.package is the stock bcachefs-tools, not the fork's"
        (!active || isFork cfg.boot.bcachefs.package))
      (expect "${name}: boot.bcachefs.modulePackage is not the fork's module (a second bcachefs.ko)"
        (!active || builtins.elem cfg.boot.bcachefs.modulePackage cfg.boot.extraModulePackages))
      (expect "${name}: the fork's userspace tools are not installed"
        (!active || builtins.any isFork cfg.environment.systemPackages))
      (expect "${name}: the stock bcachefs-tools is in system.fsPackages"
        (!(active && lib.hasPrefix "server" name)
          || !(builtins.elem stockTools cfg.system.fsPackages)))
    ] (drv c);

  report = lib.concatStringsSep "\n"
    (lib.mapAttrsToList (n: c: "${n}: ${builtins.seq (checked n c) (drv c)}") variants);
in
pkgs.runCommand "modules-eval" { inherit report; } ''
  printf '%s\n' "$report" | tee "$out"
''
