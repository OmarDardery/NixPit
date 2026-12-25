# NixPit architecture and release plan

## Goal and invariants

NixPit is a template for NixOS home servers and hypervisors managed from Cockpit. Users declare workloads in their own Git repositories; NixPit pins each repository as a flake input and deploys it. Cockpit is the only web control plane; there is no Incus, Portainer or Arcane.

| Layer | Responsibility |
|---|---|
| Host (`modules/host.nix`) | NixOS, KVM/Libvirt via NixVirt, Podman, Cockpit, sops-nix, `nixpit_kvmstat.ko`, CLIs |
| Wrapper flake (`/etc/nixpit`) | Generated from the repo registry; `flake.lock` records every deployed revision; local git history |
| Workload repos | Plain NixOS modules, Compose files, Dockerfiles, SOPS-encrypted env files |
| Compiler (`modules/workloads.nix`) | Validates and compiles workloads into Podman, Libvirt, Caddy, firewall and sops-nix config |
| Control plane (`cockpit/`) | Repo list, add/remove, deploy keys, Update / Update all / Update system / Rollback, secrets, VM Health |
| Host state (`/var/lib/nixpit`, 0700) | Repo registry, deploy keys, SSH aliases and known hosts, Age identity, last update status |

## Deployment transaction (implemented in `nixpit-repo`)

1. Under one host-wide `flock`, render `flake.nix` and SSH aliases from the registry.
2. `nix flake update repo-<name>…` (or `nixpit` for Update system) fetches the branch heads over each repo's deploy key.
3. `nixos-rebuild build`, then `switch`. On any failure, restore the previous `flake.lock`; a failed switch also switches back to the previous generation. Record the result in `status.json`.
4. On success, commit `flake.nix`, `flake.lock` and `host.json` to the local git history of `/etc/nixpit`.
5. Rollback switches to the previous generation and restores the lock from the previous commit. Neither step touches volumes or VM disks.

Auto-sync stays disabled until health checks after switch are implemented.

## Workload contract

Repo Nix modules set `services.nixpit.workloads.containers.<name>` (image, ports, volumes, network, domain, env, dependsOn, USB devices, `secretName`, `repo`) and `services.nixpit.workloads.vms.<name>` (UUID, vCPUs, memory, existing disk, network, USB vendor:product IDs, active), or any NixOS option. Compose files and Dockerfiles stay standard and are run from the locked store path under a stable project name (`nixpit-<repo>`). Bind-mount directories are created only under approved data roots; public TCP/UDP ports open the firewall; loopback bindings do not. Duplicate ports or domains, bad identifiers, path traversal and ambiguous secrets fail evaluation.

## Host-flake mode

With `services.nixpit.selfManaged = false`, a host's own flake imports `nixosModules.default` and there is no `/etc/nixpit` wrapper. `nixpit-repo` then only answers `list` and `status` from the repositories that flake loads; every other command, and so every secret edit, is refused. The transaction and rollback guarantees above do not apply: they are that flake's responsibility.

## Kernel module

See [kernel-module.md](kernel-module.md).

## Release gates (not yet complete)

- [ ] Pin a committed flake.lock; evaluate a full NixOS test configuration and run a boot/install VM integration test. Verify NixVirt templates, storage pools, USB and network XML against real Libvirt; verify Cockpit plugin packaging and systemd units.
- [ ] Complete network bootstrap: optional validated static IPv4 with rollback on failed connectivity, DNS and gateway, keep DHCP as default. Preserve administrator, hardware, boot and stateVersion.
- [ ] Add schema and validation for all workload inputs; restrict host mounts, reject duplicates (basic duplicate container/VM checks already added), validate firewall protocols/ranges, network dependencies and Caddy domain uniqueness. Require explicit secret files and never put secret values into Nix evaluation.
- [ ] Implement root-owned transactional backend with safe paths, symlink defenses, privilege checks, atomic file writes, allowlisted operations and verified SSH keys; per-repository deploy keys or dedicated service identity, secret scanning and explicit staging. Existing UI uses Cockpit root commands and is not a security boundary.
- [ ] Implement immutable workload snapshots, revision-aware Compose restart/rebuild, transactional deploy and rollback, shared sync lock, persistent toggle, retries, and health checks. Prototype currently reads mutable checkouts and Compose systemd health is not container health. Auto-sync service and UI activation are disabled until this is fixed.
- [ ] Complete UI status/operations for VMs via Libvirt, actual Compose health, onboarding deployment state, validated form fields, preserve raw fields, errors and concurrency control, correct HTTP/HTTPS links, and safe secrets editor. Test UI workflows.
- [ ] Test recovery, backup/restore of persistent data and local secrets independently of generation rollback, and ensure garbage collection retains rollback targets.

## Acceptance

A clean supported NixOS host installs without losing network or login access. An admin can onboard multiple independent repositories, declare a container, VM and Compose stack, deploy, restart, view logs, and roll back a failed change without losing data or secrets. Git revisions and the active generation agree; invalid or dirty inputs never silently replace the working deployment. Automated CI exercises these cases before calling the project production-ready.
