# modules/repo-module.nix — Turn locked repository sources into a NixOS module.
#
# What: `repos: module`, exported as `nixpit.lib.repoModule`. `repos` maps a repo name
#       to its locked source (a `flake = false` input or any store path).
# How:  Imports each repo's `workloads.nix`, `default.nix` and `nix/*.nix`, and records
#       the sources in `services.nixpit.repoSources` for the Compose/Dockerfile/SOPS
#       compiler in modules/workloads.nix. Imports are computed outside `config`, so
#       there is no module-system recursion.
# Why:  Repos stay plain Nix/Compose/Dockerfile repos; the wrapper flake pins them.
{ lib }:
repos:
let
  identRegex = "^[a-zA-Z0-9][a-zA-Z0-9._-]*$";

  nixFiles = name: src:
    let
      dir = toString src;
      _name = if builtins.match identRegex name != null then name
              else throw "NixPit: invalid repository name '${name}'";
      root = builtins.filter builtins.pathExists [ "${dir}/workloads.nix" "${dir}/default.nix" ];
      sub =
        if builtins.pathExists "${dir}/nix" then
          let entries = builtins.readDir "${dir}/nix";
          in map (f: "${dir}/nix/${f}")
            (lib.sort (a: b: a < b)
              (builtins.filter (f: entries.${f} == "regular" && lib.hasSuffix ".nix" f)
                (builtins.attrNames entries)))
        else [];
    in assert _name == name; root ++ sub;
in {
  imports = lib.concatLists (lib.mapAttrsToList nixFiles repos);
  services.nixpit.repoSources = lib.mapAttrs (_: src: toString src) repos;
}
