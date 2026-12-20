# NixPit workload repository template

Copy these files into your own Git repository. In Cockpit, open **NixPit**, add the repository, add the shown deploy key to it, and click **Update**.

- `workloads.nix`, `default.nix`, `nix/*.nix` — NixOS modules. Declare `services.nixpit.workloads.containers.*`, `services.nixpit.workloads.vms.*`, or any NixOS option (`services.*`, `networking.*`).
- `compose.yaml` (or `docker-compose.yml`) — run with `podman-compose` as project `nixpit-<repo>`. A standalone `Dockerfile` (no Compose file) is built and run as `nixpit-<repo>`.
- `secrets/<name>.sops.env` and `.sops.yaml` — created from the panel's **Secrets** section (or `nixpit-secrets repo-set <repo> <name>`), encrypted with SOPS to the host Age key and any teammate keys already in `.sops.yaml`. On update, sops-nix decrypts them into RAM at `/run/secrets/nixpit/<repo>/<name>`. Never commit plaintext `.env` files.

Every Update pins the branch head in `/etc/nixpit/flake.lock`, so the host always runs an exact, recorded commit of this repository.
