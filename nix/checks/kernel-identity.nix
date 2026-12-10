# The kernel that ships is the kernel that is tested.
#
# `packages.kernel` (nix/kernel.nix, the default `mkKernel`) is what a consumer
# builds and runs. The headline VM suites - bcachefs, encoded-limits,
# encoded-move, encoded-tls - are only evidence about it if they boot that very
# derivation, and so are the NixOS modules. They used to each carry their own
# copy of the kernel config, and the copies drifted. This check holds the
# property: it compares derivation *paths*, at evaluation time, and fails if any
# differ. It builds nothing - the runCommand only compares strings.
#
# @kernel   the shipped kernel (packages.kernel)
# @booted   { <label> = <kernel derivation a suite or module boots>; }, one entry
#           per node of each suite
#
# The path strings are used with their context discarded: they are being
# compared, not depended on, and depending on them would build the kernel.
{ pkgs, kernel, booted }:

let
  inherit (pkgs) lib;

  path = k: builtins.unsafeDiscardStringContext k.drvPath;
  shipped = path kernel;

  rows = lib.mapAttrsToList (label: k: { inherit label; drv = path k; }) booted;
  bad = builtins.filter (r: r.drv != shipped) rows;

  report = lib.concatMapStringsSep "\n"
    (r: "${if r.drv == shipped then "ok      " else "DIFFERS "}${r.label}: ${r.drv}") rows;
in
pkgs.runCommand "kernel-identity"
  {
    passAsFile = [ "report" ];
    inherit report shipped;
    nBad = toString (builtins.length bad);
  }
  ''
    {
      echo "shipped (packages.kernel): $shipped"
      cat "$reportPath"; echo
    } | tee "$out"
    if [ "$nBad" != 0 ]; then
      echo "kernel-identity: $nBad suite/module kernel(s) differ from the shipped kernel;" >&2
      echo "they must all come from nix/kernel.nix's default mkKernel." >&2
      exit 1
    fi
  ''
