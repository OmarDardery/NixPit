# Shared CLI script derivations wrapped with pkgs.writeShellApplication.
# Reused by modules/host.nix and flake.nix so runtimeInputs stay in one place.
# nixos-rebuild is taken from the host's PATH so it matches the running system.
# `externalRepos` (repo name -> source) makes the CLIs read-only: the host's own flake deploys.
{ pkgs, externalRepos ? null }:

rec {
  nixpit-repo = pkgs.writeShellApplication {
    name = "nixpit-repo";
    runtimeInputs = with pkgs; [ git openssh jq coreutils util-linux nix ];
    text = pkgs.lib.optionalString (externalRepos != null) ''
      export NIXPIT_EXTERNAL_REPOS=${pkgs.lib.escapeShellArg (builtins.toJSON externalRepos)}
    '' + builtins.readFile ./nixpit-repo.sh;
  };

  nixpit-secrets = pkgs.writeShellApplication {
    name = "nixpit-secrets";
    runtimeInputs = with pkgs; [ nixpit-repo git openssh sops age jq coreutils findutils gnused gnugrep ];
    text = builtins.readFile ./nixpit-secrets.sh;
  };

  nixpit-install = pkgs.writeShellApplication {
    name = "nixpit-install";
    runtimeInputs = with pkgs; [ nixpit-repo nix nixos-rebuild iproute2 jq coreutils git ];
    text = builtins.readFile ./install.sh;
  };
}
