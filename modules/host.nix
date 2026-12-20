# modules/host.nix — NixPit host platform.
#
# What: KVM/Libvirt (NixVirt) with the default NAT network and storage pool, rootful
#       Podman, Cockpit with the NixPit panels, the nixpit_kvmstat.ko kernel module,
#       sops-nix with the host Age identity, and the nixpit-repo/nixpit-secrets CLIs.
# Why:  Separates the stable OS platform from workload repositories, which are pinned
#       as flake inputs and compiled by modules/workloads.nix.

{ config, lib, pkgs, nixvirt, ... }:

let
  cfg = config.services.nixpit;
  cli = import ../scripts/packages.nix { inherit pkgs; };

  # Package a Cockpit web plugin directory into /share/cockpit/<dest>/ along with
  # the shared Vercel dark stylesheet (cockpit/theme.css).
  # passthru.cockpitPath = [] tells NixOS's services.cockpit module where to link it.
  mkCockpitPlugin = { pname, version, src, dest }: pkgs.stdenv.mkDerivation {
    inherit pname version src;
    passthru.cockpitPath = [];
    installPhase = ''
      mkdir -p $out/share/cockpit/${dest}
      cp manifest.json index.html app.js $out/share/cockpit/${dest}/
      cp ${../cockpit/theme.css} $out/share/cockpit/${dest}/theme.css
    '';
  };

  cockpit-nixpit = mkCockpitPlugin {
    pname = "cockpit-nixpit";
    version = "5.0.0";
    src = ../cockpit;
    dest = "nixpit";
  };

  cockpit-vmhealth = mkCockpitPlugin {
    pname = "cockpit-nixpit-vmhealth";
    version = "2.0.0";
    src = ../cockpit/vmhealth;
    dest = "nixpit-vmhealth";
  };

  # Compile nixpit_kvmstat.ko against the exact kernelPackages configured on this host.
  nixpit-kvmstat = config.boot.kernelPackages.callPackage ../kernel/nixpit-kvmstat { };
in {
  options.services.nixpit = {
    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/nixpit";
      description = "Host-only NixPit state: repo registry, deploy keys, SSH config and Age key.";
    };
    kvmstat.enable = lib.mkEnableOption "the nixpit_kvmstat per-VM KVM statistics kernel module" // {
      default = true;
    };
  };

  config = {
    nix.settings.experimental-features = [ "nix-command" "flakes" ];

    # Build and auto-load KVM, vhost_net, tun, and our nixpit_kvmstat.ko module at boot.
    # Nested virtualization options are set for both Intel and AMD via modprobe.d rather
    # than forcing kvm_intel/kvm_amd in boot.kernelModules (which fails on the other CPU).
    boot.extraModulePackages = lib.optional cfg.kvmstat.enable nixpit-kvmstat;
    boot.kernelModules = [
      "kvm"
      "vhost_net"
      "tun"
    ] ++ lib.optional cfg.kvmstat.enable "nixpit_kvmstat";
    boot.extraModprobeConfig = ''
      options kvm_intel nested=1
      options kvm_amd nested=1
    '';

    # Enable KVM/Libvirt via NixVirt and declaratively provision the default NAT bridge
    # network (virbr0, 192.168.122.0/24) and default directory pool (/var/lib/libvirt/images).
    virtualisation.libvirt = {
      enable = true;
      swtpm.enable = true;
      connections."qemu:///system" = {
        networks = [
          {
            active = true;
            definition = nixvirt.lib.network.writeXML (nixvirt.lib.network.templates.bridge {
              name = "default";
              uuid = "b7a1e620-3f2e-4f4c-8d8a-9c1e2f3a4b5c";
              bridge_name = "virbr0";
              subnet_byte = 122;
            });
          }
        ];
        pools = [
          {
            active = true;
            definition = nixvirt.lib.pool.writeXML {
              type = "dir";
              name = "default";
              uuid = "a8c9f8b8-4c5d-4d6e-9f7a-1b2c3d4e5f60";
              target = { path = "/var/lib/libvirt/images"; };
            };
          }
        ];
      };
    };

    # Configure QEMU/KVM runtime: virtiofsd for shared host folders and SPICE USB redirection.
    virtualisation.libvirtd = {
      onBoot = "ignore";
      onShutdown = "shutdown";
      qemu = {
        package = pkgs.qemu_kvm;
        runAsRoot = true;
        vhostUserPackages = [ pkgs.virtiofsd ];
      };
    };

    virtualisation.spiceUSBRedirection.enable = true;

    # Rootful Podman with Docker CLI compatibility and container DNS enabled.
    virtualisation.podman = {
      enable = true;
      dockerCompat = true;
      defaultNetwork.settings.dns_enabled = true;
    };

    # Trust virbr0 in the host firewall so VMs can get DHCP leases and DNS from dnsmasq.
    networking.firewall.trustedInterfaces = [ "virbr0" ];

    # Configure sops-nix to use the single host Age identity (/var/lib/nixpit/sops/age/keys.txt).
    # Keeping the literal path prevents Nix store-context errors when tests override cfg.stateDir.
    sops.age = {
      keyFile = lib.mkDefault "/var/lib/nixpit/sops/age/keys.txt";
      generateKey = lib.mkDefault true;
      sshKeyPaths = lib.mkDefault [];
    };
    sops.gnupg.sshKeyPaths = lib.mkDefault [];

    # Host-only state. Deploy keys and the Age key never leave these 0700 directories.
    systemd.tmpfiles.rules = [
      "d /var/lib/libvirt/images 0711 root root -"
      "d ${cfg.stateDir} 0700 root root -"
      "d ${cfg.stateDir}/keys 0700 root root -"
      "d ${cfg.stateDir}/ssh 0700 root root -"
      "d ${cfg.stateDir}/sops 0700 root root -"
      "d ${cfg.stateDir}/sops/age 0700 root root -"
      "d /run/nixpit 0700 root root -"
    ];

    # Per-repo SSH host aliases (`nixpit-<repo>`) written by `nixpit-repo render`, so both
    # `nix flake update` and git use each repo's own deploy key without GIT_SSH_COMMAND.
    programs.ssh.extraConfig = ''
      Include ${cfg.stateDir}/ssh/config
    '';

    # Enable Cockpit web control plane on port 9090 with VMs, Podman, and NixPit panels.
    services.cockpit = {
      enable = true;
      openFirewall = true;
      plugins = [
        pkgs.cockpit-machines
        pkgs.cockpit-podman
        cockpit-nixpit
      ] ++ lib.optional cfg.kvmstat.enable cockpit-vmhealth;
    };

    # Host CLI tools needed by Cockpit actions, Libvirt/QEMU, Podman Compose, and SOPS.
    environment.systemPackages = with pkgs; [
      cli.nixpit-repo
      cli.nixpit-secrets
      sops
      age
      libvirt
      qemu_kvm
      podman-compose
      pciutils
      usbutils
      git
      jq
      openssh
    ];
  };
}
