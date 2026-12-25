# flake.nix — NixPit: a Cockpit-managed NixOS home-server/hypervisor template.
#
# What: Pins nixpkgs, NixVirt and sops-nix and exports the host module, `lib.repoModule`
#       (used by the generated /etc/nixpit wrapper flake), the installer, the
#       nixpit_kvmstat.ko kernel module, checks, and a disposable NixOS VM test.
# Why:  Keeps kernel headers, packages and tests reproducible via flake.lock.

{
  description = "NixPit — Cockpit-managed NixOS home server and hypervisor";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixvirt = {
      url = "https://flakehub.com/f/AshleyYakeley/NixVirt/*.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };
  outputs = { self, nixpkgs, nixvirt, sops-nix, ... }: let
    system = "x86_64-linux";
    pkgs = nixpkgs.legacyPackages.${system};
    cli = import ./scripts/packages.nix { inherit pkgs; };

    # Minimal NixOS evaluation fixture used by CI and to extract the target kernelPackages.
    ciSystem = nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        self.nixosModules.default
        {
          system.stateVersion = "25.11";
          boot.loader.grub.enable = false;
          fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
        }
      ];
    };

    kvmstat = ciSystem.config.boot.kernelPackages.callPackage ./kernel/nixpit-kvmstat { };
    repoModule = import ./modules/repo-module.nix { inherit (nixpkgs) lib; };

    # Encrypt `KEY=VALUE` text with a fresh Age key: $out/keys.txt and $out/<name>.sops.env.
    sopsFixture = name: text: pkgs.runCommand "nixpit-sops-${name}" {
      nativeBuildInputs = [ pkgs.age pkgs.sops ];
    } ''
      mkdir -p "$out"
      age-keygen -o "$out/keys.txt" 2>/dev/null
      printf '%s\n' ${pkgs.lib.escapeShellArg text} > plain.env
      SOPS_AGE_KEY_FILE="$out/keys.txt" sops --encrypt --age "$(age-keygen -y "$out/keys.txt")" \
        --input-type dotenv --output-type dotenv plain.env > "$out/${name}.sops.env"
    '';
    webSecret = sopsFixture "web" "WEB_TOKEN=fixture-sops-token";
    composeSecret = sopsFixture "compose" "COMPOSE_API_KEY=compose-sops-key";
    dfSecret = sopsFixture "dockerfile" "DF_SECRET=df-ok";
    vmSecret = sopsFixture "app" "VM_SOPS_OK=yes";

    # Fixture workload repo: Nix modules, compose.yaml and SOPS secrets, as a store path
    # exactly like a locked `flake = false` input.
    fixtureRepo = pkgs.runCommand "nixpit-fixture-repo" {} ''
      mkdir -p "$out/nix" "$out/secrets"
      cp ${webSecret}/web.sops.env ${composeSecret}/compose.sops.env "$out/secrets/"
      cat > "$out/nix/web.nix" <<'NIX'
      { ... }: {
        services.nixpit.workloads.containers.web = {
          image = "docker.io/library/nginx:alpine";
          ports = [ "8080:80" "5353:5353/udp" "[::]:8443:443/tcp" ];
          volumes = [ "/var/lib/web:/data" "/etc/nixpit-forbidden:/ro:ro" ];
          network = "app-net";
          domain = "app.home.arpa";
          secretName = "web";
        };
      }
NIX
      cat > "$out/nix/local-only.nix" <<'NIX'
      { ... }: {
        services.nixpit.workloads.containers.local-only = {
          image = "docker.io/library/redis:alpine";
          ports = [ "127.0.0.1:3000:3000" "[::1]:3001:3001" ];
        };
      }
NIX
      cat > "$out/nix/vm-default.nix" <<'NIX'
      { ... }: {
        services.nixpit.workloads.vms.vm-default = {
          uuid = "cc7439ed-36af-4696-a6f2-1f0c4474d87e";
          vcpus = 2;
          memoryGiB = 2;
          disk = "debian-13.qcow2";
          network = "default";
          usbPassthrough = [ "0bda:8812" ];
          active = true;
        };
      }
NIX
      cat > "$out/nix/vm-bridge.nix" <<'NIX'
      { ... }: {
        services.nixpit.workloads.vms.vm-bridge = {
          uuid = "dd7439ed-36af-4696-a6f2-1f0c4474d87f";
          vcpus = 4;
          memoryGiB = 4;
          disk = "/var/lib/libvirt/images/custom.qcow2";
          network = "br0";
          active = false;
        };
      }
NIX
      cat > "$out/compose.yaml" <<'YAML'
      services:
        demo:
          image: docker.io/library/alpine:3.20
          command: ["sleep", "infinity"]
YAML
    '';

    # Standalone Dockerfile + SOPS secret (no compose.yaml).
    dockerfileRepo = pkgs.runCommand "nixpit-dockerfile-repo" {} ''
      mkdir -p "$out/secrets"
      cp ${dfSecret}/dockerfile.sops.env "$out/secrets/"
      printf 'FROM alpine:3.20\nCMD ["sleep", "10"]\n' > "$out/Dockerfile"
    '';

    # Repo for the VM test: only a secret and a trivial module (no image pulls offline).
    vmRepo = pkgs.runCommand "nixpit-vm-repo" {} ''
      mkdir -p "$out/secrets"
      cp ${vmSecret}/app.sops.env "$out/secrets/"
      printf '{ ... }: { environment.etc."nixpit-vm-repo".text = "loaded"; }\n' > "$out/workloads.nix"
    '';

    # Evaluate the full NixPit module with the given repos, as the wrapper flake does.
    mkFixtureSystem = repos: (nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        self.nixosModules.default
        (repoModule repos)
        {
          system.stateVersion = "25.11";
          boot.loader.grub.enable = false;
          fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
        }
      ];
    }).config;

    fixtureCfg = mkFixtureSystem { test-repo = fixtureRepo; };
    dockerfileCfg = mkFixtureSystem { df-repo = dockerfileRepo; };

    # Single-file repo for fail-closed negative tests.
    mkBadRepo = name: nixText: pkgs.writeTextDir "workloads.nix" nixText;
  in {
    apps.${system}.install = {
      type = "app";
      program = "${cli.nixpit-install}/bin/nixpit-install";
      meta.description = "Install and configure NixPit on an existing NixOS host";
    };

    packages.${system} = {
      default = cli.nixpit-install;
      inherit kvmstat;

      # Disposable NixOS VM test: nixpit_kvmstat.ko logs the events of a real
      # guest, Libvirt/NixVirt and Cockpit plugins are present, and a repo secret pinned
      # through `lib.repoModule` is decrypted into RAM by sops-nix.
      vm-test = pkgs.testers.runNixOSTest {
        name = "nixpit-vm-test";
        nodes.machine = { lib, ... }: {
          imports = [ self.nixosModules.default (repoModule { demo = vmRepo; }) ];
          virtualisation.memorySize = 2048;
          virtualisation.cores = 2;

          # Seed the test Age private key before sops-nix's setupSecrets activation runs.
          system.activationScripts.seedVmAgeKey = lib.stringAfter [ ] ''
            install -d -m 0700 /var/lib/nixpit/sops/age
            cp ${vmSecret}/keys.txt /var/lib/nixpit/sops/age/keys.txt
            chmod 0600 /var/lib/nixpit/sops/age/keys.txt
          '';
          system.activationScripts.setupSecrets.deps = [ "seedVmAgeKey" ];
        };
        testScript = ''
          machine.start()
          machine.wait_for_unit("multi-user.target")
          machine.wait_for_unit("libvirtd.service")
          machine.wait_for_unit("cockpit.socket")
          machine.succeed("systemctl show -p Result nixvirt.service | grep -q 'Result=success'")

          # 1. The kernel module is loaded and its thread is running.
          assert "nixpit_kvmstat" in machine.succeed("lsmod")
          machine.succeed("pgrep -x nixpit_kvmstat")

          # 2. With nested KVM, a real guest is logged under its QEMU pid.
          if machine.succeed("test -e /dev/kvm && echo yes || echo no").strip() == "yes":
            machine.succeed("qemu-system-x86_64 -accel kvm -m 64 -display none -nodefaults -daemonize -pidfile /run/q.pid")
            pid = int(machine.succeed("cat /run/q.pid"))
            machine.wait_until_succeeds(f"journalctl -k | grep -E 'nixpit_kvmstat: pid={pid} pauses=[1-9]'")
            machine.succeed(f"kill {pid}")
          else:
            print("SKIP: /dev/kvm unavailable (no nested virtualization); event counting not exercised")

          # 3. The module unloads and reloads cleanly while kvm stays loaded.
          machine.succeed("rmmod nixpit_kvmstat")
          machine.succeed("modprobe nixpit_kvmstat")
          machine.succeed("pgrep -x nixpit_kvmstat")

          # 4. Libvirt default network & pool, Cockpit plugins.
          assert "active" in machine.succeed("virsh net-list --all")
          assert "active" in machine.succeed("virsh pool-list --all")
          for p in ("nixpit", "nixpit-vmhealth"):
            machine.succeed(f"test -r /etc/cockpit/share/cockpit/{p}/manifest.json")
            machine.succeed(f"test -r /etc/cockpit/share/cockpit/{p}/theme.css")
            machine.succeed(f"test -r /etc/cockpit/share/cockpit/{p}/theme.js")
            machine.succeed(f"test -r /etc/cockpit/share/cockpit/{p}/fonts/geist.woff2")

          # 5. Repo module imported and its SOPS secret decrypted into RAM only.
          assert machine.succeed("cat /etc/nixpit-vm-repo").strip() == "loaded"
          assert machine.succeed("stat -c '%a' /run/secrets/nixpit/demo/app").strip() == "400"
          assert machine.succeed("cat /run/secrets/nixpit/demo/app").strip() == "VM_SOPS_OK=yes"
        '';
      };
    };

    # Used by the generated wrapper flake: `nixpit.lib.repoModule { <name> = <locked input>; }`.
    lib.repoModule = repoModule;

    # Host module imported by real hosts and test fixtures.
    nixosModules.default = { ... }: {
      imports = [
        nixvirt.nixosModules.default
        sops-nix.nixosModules.sops
        ./modules/host.nix
        ./modules/workloads.nix
      ];
      _module.args.nixvirt = nixvirt;
    };

    nixosConfigurations.ci = ciSystem;

    checks.${system} = {
      # Verify all platform binaries, Cockpit plugins, and nixpit_kvmstat.ko exist in the build.
      platform-paths = let
        config = ciSystem.config;
      in pkgs.runCommand "nixpit-platform-paths" {} ''
        test -x ${pkgs.podman-compose}/bin/podman-compose
        test -x ${pkgs.cockpit}/bin/cockpit-bridge
        test -r ${pkgs.cockpit-machines}/share/cockpit/machines/manifest.json
        test -r ${pkgs.cockpit-podman}/share/cockpit/podman/manifest.json
        test -x ${pkgs.libvirt}/bin/virsh
        test -x ${pkgs.qemu_kvm}/bin/qemu-system-x86_64
        test -x ${pkgs.virtiofsd}/bin/virtiofsd
        test -x ${pkgs.swtpm}/bin/swtpm
        test -x ${pkgs.sops}/bin/sops
        test -x ${pkgs.age}/bin/age-keygen
        test -x ${cli.nixpit-repo}/bin/nixpit-repo
        test -x ${cli.nixpit-secrets}/bin/nixpit-secrets
        test -n "$(find ${kvmstat}/lib/modules -type f -name 'nixpit_kvmstat.ko*' | head -n 1)"
        ${pkgs.lib.concatMapStringsSep "\n" (plugin:
          "test -d ${plugin}/share/cockpit") config.services.cockpit.plugins}
        touch $out
      '';

      # Verify JS syntax of both Cockpit panels with Node.js.
      javascript = pkgs.runCommand "nixpit-js-check" { nativeBuildInputs = [ pkgs.nodejs ]; } ''
        node --check ${./cockpit/app.js}
        node --check ${./cockpit/vmhealth/app.js}
        touch $out
      '';

      # Verify nixpit_kvmstat.ko compiles cleanly and exposes GPL license + kernel vermagic.
      kvmstat-ko = pkgs.runCommand "nixpit-kvmstat-ko-check" {
        nativeBuildInputs = [ pkgs.kmod pkgs.xz pkgs.zstd ];
      } ''
        ko=$(find ${kvmstat}/lib/modules -type f -name 'nixpit_kvmstat.ko*' | head -n 1)
        test -n "$ko"
        cp "$ko" ./
        fname=$(basename "$ko")
        case "$fname" in
          *.xz) xz -d "$fname"; fname="''${fname%.xz}" ;;
          *.zst) zstd -d "$fname"; fname="''${fname%.zst}" ;;
        esac
        modinfo "./$fname" | tee modinfo.txt
        grep -q '^license:[[:space:]]*GPL$' modinfo.txt
        grep -q '^vermagic:' modinfo.txt
        touch $out
      '';

      # End-to-end nixpit-repo/nixpit-secrets tests (tests/cli.sh) against local Git repos,
      # a dummy platform flake and a stub nixos-rebuild, using a private Nix store.
      cli-tests = pkgs.runCommand "nixpit-cli-tests" {
        nativeBuildInputs = [ cli.nixpit-repo cli.nixpit-secrets pkgs.git pkgs.jq pkgs.util-linux ];
      } ''
        export HOME="$TMPDIR/home" NIX_REMOTE="local?root=$TMPDIR/nix" NIX_CONFIG="experimental-features = nix-command flakes"
        bash ${./tests/cli.sh}
        touch $out
      '';

      # Verify workloads.nix compiles Nix modules, Compose, Dockerfile, Caddy, sops-nix, and VM XMLs.
      workloads-eval = let
        domains = fixtureCfg.virtualisation.libvirt.connections."qemu:///system".domains;
        networks = fixtureCfg.virtualisation.libvirt.connections."qemu:///system".networks;
        pools = fixtureCfg.virtualisation.libvirt.connections."qemu:///system".pools;
        tcpPorts = fixtureCfg.networking.firewall.allowedTCPPorts;
        udpPorts = fixtureCfg.networking.firewall.allowedUDPPorts;
        tmpRules = fixtureCfg.systemd.tmpfiles.rules;
        caddyOn = fixtureCfg.services.caddy.enable;
        hasVhost = fixtureCfg.services.caddy.virtualHosts ? "http://app.home.arpa";
        hasNetUnit = fixtureCfg.systemd.services ? "podman-network-app-net";
        hasComposeUnit = fixtureCfg.systemd.services ? "homelab-compose-test-repo";
        composeExec = fixtureCfg.systemd.services."homelab-compose-test-repo".serviceConfig.ExecStart;
        composeEnvFiles = fixtureCfg.systemd.services."homelab-compose-test-repo".serviceConfig.EnvironmentFile or [];
        composeSopsPath = fixtureCfg.sops.secrets."nixpit/test-repo/compose".path;
        hasSopsSecret = fixtureCfg.sops.secrets ? "nixpit/test-repo/web";
        webEnvFiles = fixtureCfg.virtualisation.oci-containers.containers.web.environmentFiles;
        sopsPath = fixtureCfg.sops.secrets."nixpit/test-repo/web".path;
        sopsManifest = fixtureCfg.system.build.sops-nix-manifest;
        hasDockerfileUnit = dockerfileCfg.systemd.services ? "homelab-dockerfile-df-repo";
        dfExec = dockerfileCfg.systemd.services."homelab-dockerfile-df-repo".serviceConfig.ExecStart;
        dfSecretPath = dockerfileCfg.sops.secrets."nixpit/df-repo/dockerfile".path;
        dom0Xml = (builtins.elemAt domains 1).definition;
        dom1Xml = (builtins.elemAt domains 0).definition;
      in
        assert builtins.length domains == 2;
        assert builtins.length networks == 1;
        assert builtins.length pools == 1;
        assert pkgs.lib.elem 8080 tcpPorts && pkgs.lib.elem 8443 tcpPorts && pkgs.lib.elem 80 tcpPorts && pkgs.lib.elem 443 tcpPorts;
        assert !(pkgs.lib.elem 3000 tcpPorts) && !(pkgs.lib.elem 3001 tcpPorts);
        assert udpPorts == [ 5353 ];
        assert caddyOn && hasVhost && hasNetUnit && hasComposeUnit;
        assert pkgs.lib.elem composeSopsPath composeEnvFiles;
        assert pkgs.lib.hasInfix (builtins.unsafeDiscardStringContext "-p nixpit-test-repo -f ${fixtureRepo}/compose.yaml up") composeExec;
        assert hasSopsSecret && pkgs.lib.hasPrefix "/run/secrets/nixpit/test-repo/" sopsPath && pkgs.lib.elem sopsPath webEnvFiles;
        assert hasDockerfileUnit && pkgs.lib.hasInfix "--env-file ${dfSecretPath}" dfExec;
        assert pkgs.lib.elem "d /var/lib/web 0755 root root -" tmpRules;
        assert !(pkgs.lib.any (r: pkgs.lib.hasInfix "/etc/nixpit-forbidden" r) tmpRules);
        pkgs.runCommand "nixpit-workloads-eval" {
          nativeBuildInputs = [ pkgs.libxml2 ];
        } ''
          test -s ${sopsManifest}
          xmllint --noout ${dom0Xml}
          xmllint --noout ${dom1Xml}
          grep -q "<interface type='network'>" ${dom0Xml} || grep -q '<interface type="network">' ${dom0Xml}
          grep -q "<source network='default'/>" ${dom0Xml} || grep -q '<source network="default"/>' ${dom0Xml}
          grep -q "<hostdev mode='subsystem' type='usb' managed='yes'>" ${dom0Xml} || grep -q '<hostdev mode="subsystem" type="usb" managed="yes">' ${dom0Xml}
          ! grep -q 'accel3d' ${dom0Xml}
          grep -q "<interface type='bridge'>" ${dom1Xml} || grep -q '<interface type="bridge">' ${dom1Xml}
          grep -q "<source bridge='br0'/>" ${dom1Xml} || grep -q '<source bridge="br0"/>' ${dom1Xml}
          grep -q "/var/lib/libvirt/images/custom.qcow2" ${dom1Xml}
          touch $out
        '';

      # Load NixPit as a module of another host's flake: that flake keeps control of updates,
      # port 53 stays free for its own DNS server, and `enable = false` leaves the host alone.
      host-flake = let
        hostCfg = settings: (nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [
            self.nixosModules.default
            (repoModule { test-repo = fixtureRepo; })
            {
              system.stateVersion = "25.11";
              boot.loader.grub.enable = false;
              fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
              services.nixpit = settings;
            }
          ];
        }).config;
        on = hostCfg { selfManaged = false; vmNetwork.dns = false; };
        off = hostCfg { enable = false; };
        # A folder of the host's flake: its files must be readable without copying it to the store first.
        folder = hostCfg { selfManaged = false; repoSources.local = ./templates/guests; };
        cliOf = cfg: pkgs.lib.findFirst (p: pkgs.lib.getName p == "nixpit-repo") null cfg.environment.systemPackages;
        network = (builtins.head on.virtualisation.libvirt.connections."qemu:///system".networks).definition;
      in
        assert on.services.cockpit.enable && on.virtualisation.libvirtd.enable;
        assert !(pkgs.lib.hasInfix "/var/lib/nixpit/ssh/config" on.programs.ssh.extraConfig);
        assert !off.services.cockpit.enable && !off.virtualisation.libvirtd.enable && !off.virtualisation.podman.enable;
        assert folder.systemd.services ? homelab-compose-local;
        assert off.sops.secrets == { } && off.virtualisation.oci-containers.containers == { } && cliOf off == null;
        pkgs.runCommand "nixpit-host-flake" { nativeBuildInputs = [ pkgs.jq pkgs.libxml2 pkgs.libvirt ]; } ''
          ${cliOf on}/bin/nixpit-repo status | jq -e '.external and .repos[0].name == "test-repo"'
          if ${cliOf on}/bin/nixpit-repo update-all; then exit 1; fi
          grep -q '<dns enable="no"' ${network}
          grep -q 'dhcp-option=option:dns-server,192.168.122.1' ${network}
          virt-xml-validate ${network} network
          touch $out
        '';

      # Verify workloads.nix fails closed on duplicate domains/ports, bad UUIDs, and traversal.
      workloads-failures = let
        evalRejects = repo:
          let
            cfg = mkFixtureSystem { bad = repo; };
            res = builtins.tryEval (builtins.deepSeq [
              cfg.networking.firewall.allowedTCPPorts
              cfg.networking.firewall.allowedUDPPorts
              cfg.services.caddy.virtualHosts
              cfg.virtualisation.libvirt.connections."qemu:///system".domains
              cfg.virtualisation.oci-containers.containers
            ] true);
          in !res.success;
      in
        assert evalRejects (mkBadRepo "dup-domain" ''
          { ... }: {
            services.nixpit.workloads.containers = {
              a = { image = "alpine:3.20"; ports = [ "8081:80" ]; domain = "dup.home.arpa"; };
              b = { image = "alpine:3.20"; ports = [ "8082:80" ]; domain = "dup.home.arpa"; };
            };
          }
        '');
        assert evalRejects (mkBadRepo "dup-port" ''
          { ... }: {
            services.nixpit.workloads.containers = {
              a = { image = "alpine:3.20"; ports = [ "8080:80" ]; };
              b = { image = "alpine:3.20"; ports = [ "8080:8080" ]; };
            };
          }
        '');
        assert evalRejects (mkBadRepo "uuid" ''
          { ... }: {
            services.nixpit.workloads.vms.vm1 = { uuid = "not-a-uuid"; disk = "vm1.qcow2"; };
          }
        '');
        assert evalRejects (mkBadRepo "net" ''
          { ... }: {
            services.nixpit.workloads.containers.a = { image = "alpine:3.20"; network = "bad;net"; };
          }
        '');
        assert evalRejects (mkBadRepo "secret" ''
          { ... }: {
            services.nixpit.workloads.containers.a = { image = "alpine:3.20"; secretName = "../escape"; };
          }
        '');
        assert evalRejects (mkBadRepo "repo-name" "{ ... }: { }") == false;
        assert !(builtins.tryEval (builtins.deepSeq (mkFixtureSystem { "bad;name" = dockerfileRepo; }).systemd.services true)).success;
        pkgs.runCommand "nixpit-workloads-failures" {} ''
          touch $out
        '';
    };
  };
}
