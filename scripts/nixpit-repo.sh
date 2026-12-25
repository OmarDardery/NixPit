#!/usr/bin/env bash
# nixpit-repo — register workload repositories and update the host from them.
#
# What: Keeps the repo registry (`$STATE_DIR/repos.json`), one ed25519 deploy key per repo,
#       and renders the wrapper flake (`$FLAKE_DIR/flake.nix`) in which every repo is a
#       `flake = false` input. `update` pins new revisions in flake.lock and rebuilds.
# How:  Every mutating command holds one shared lock. Updates are transactional: the
#       previous flake.lock is restored if locking, building or switching fails, and a
#       failed switch also rolls the system back to the previous generation. Successful
#       updates are committed to the local git history of $FLAKE_DIR.
# Why:  The deployed state is exactly "flake.lock + host config", so every revision the
#       host ran is recorded, and SSH keys stay in host state, never in Git or the store.
#
# External mode: when NixPit is a module in the host's own flake
# (`services.nixpit.selfManaged = false`), the wrapper sets NIXPIT_EXTERNAL_REPOS to a JSON
# object of repo name -> source. Only `list` and `status` work then; that flake deploys.

set -euo pipefail

STATE_DIR="${NIXPIT_STATE_DIR:-/var/lib/nixpit}"
FLAKE_DIR="${NIXPIT_FLAKE_DIR:-/etc/nixpit}"
LOCK_FILE="${NIXPIT_LOCK_FILE:-/run/nixpit/lock}"
REBUILD="${NIXPIT_REBUILD:-nixos-rebuild}"
LOCK_TIMEOUT="${NIXPIT_LOCK_TIMEOUT:-600}"
HOST_CONFIG="${NIXPIT_HOST_CONFIG:-/etc/nixos/configuration.nix}"
REPOS_FILE="${STATE_DIR}/repos.json"
KEYS_DIR="${STATE_DIR}/keys"
SSH_DIR="${STATE_DIR}/ssh"
STATUS_FILE="${STATE_DIR}/status.json"
HOST_FILE="${FLAKE_DIR}/host.json"
EXTERNAL_REPOS="${NIXPIT_EXTERNAL_REPOS:-}"
NIX=(nix --extra-experimental-features 'nix-command flakes')

die() {
  echo "nixpit-repo: $*" >&2
  exit 1
}

# Names become flake input names, unit names and file names.
validate_name() {
  [[ "$1" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ && ${#1} -le 48 ]] || die "invalid repo name '$1'"
}

validate_branch() {
  [[ "$1" =~ ^[a-zA-Z0-9._/-]+$ && "$1" != *..* && "$1" != /* && "$1" != */ ]] || die "invalid branch '$1'"
}

# URLs are embedded in generated Nix and SSH config, so allow a strict character set only.
validate_url() {
  [[ "$1" =~ ^[A-Za-z0-9._~:/@+-]+$ ]] || die "unsupported characters in url '$1'"
  [[ "$1" =~ ^(git@[A-Za-z0-9._-]+:[A-Za-z0-9._/~+-]+|ssh://[A-Za-z0-9._-]+@[A-Za-z0-9._-]+(:[0-9]+)?/[A-Za-z0-9._/~+-]+|https://[A-Za-z0-9._-]+(:[0-9]+)?/[A-Za-z0-9._/~+-]+|file:///[A-Za-z0-9._/~+-]+)$ ]] \
    || die "unsupported repository url '$1' (use git@host:path, ssh://user@host/path, https:// or file:///)"
}

ensure_dirs() {
  install -d -m 0700 "$STATE_DIR" "$KEYS_DIR" "$SSH_DIR"
  [[ -f "$REPOS_FILE" ]] || atomic_write "$REPOS_FILE" 0600 '[]'
}

# Write via a temp file in the target directory and rename, so readers never see partial files.
atomic_write() {
  local target="$1" mode="$2" content="$3" tmp
  tmp="$(mktemp "${target}.tmp.XXXXXX")"
  chmod "$mode" "$tmp"
  printf '%s\n' "$content" > "$tmp"
  mv -f "$tmp" "$target"
}

# Serialize every mutating command (also used by the Cockpit panel and nixpit-secrets).
with_lock() {
  install -d -m 0700 "$(dirname "$LOCK_FILE")"
  exec 9>"$LOCK_FILE"
  flock -w "$LOCK_TIMEOUT" 9 || die "another NixPit operation is still running"
  "$@"
}

repo_field() {
  jq -er --arg n "$1" --arg f "$2" '.[] | select(.name == $n) | .[$f] // empty' "$REPOS_FILE"
}

repo_exists() {
  jq -e --arg n "$1" 'any(.[]; .name == $n)' "$REPOS_FILE" >/dev/null
}

# Split an SSH url into "user host port path"; prints nothing for non-SSH urls.
ssh_parts() {
  local url="$1"
  if [[ "$url" =~ ^git@([^:]+):(.+)$ ]]; then
    printf '%s %s %s %s\n' git "${BASH_REMATCH[1]}" 22 "${BASH_REMATCH[2]}"
  elif [[ "$url" =~ ^ssh://([^@]+)@([^:/]+)(:([0-9]+))?/(.+)$ ]]; then
    printf '%s %s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[4]:-22}" "${BASH_REMATCH[5]}"
  fi
}

# URL git uses to clone the repo (SSH urls go through the per-repo host alias).
git_url() {
  local name="$1" url="$2" parts
  parts="$(ssh_parts "$url")"
  if [[ -n "$parts" ]]; then
    read -r user _ _ path <<< "$parts"
    printf 'ssh://%s@nixpit-%s/%s\n' "$user" "$name" "$path"
  else
    printf '%s\n' "$url"
  fi
}

# Flake input URL for the repo, pinned to its branch.
flake_url() {
  local name="$1" url="$2" branch="$3"
  printf 'git+%s?ref=%s\n' "$(git_url "$name" "$url")" "$branch"
}

generate_key() {
  local name="$1" key="${KEYS_DIR}/$1.ed25519"
  rm -f "$key" "$key.pub"
  ssh-keygen -q -t ed25519 -f "$key" -N "" -C "nixpit:${name}"
  chmod 0600 "$key"
  chmod 0644 "$key.pub"
}

# Regenerate the SSH alias config and the wrapper flake from the registry and host.json.
render() {
  ensure_dirs
  [[ -f "$HOST_FILE" ]] || die "missing $HOST_FILE (run the installer first)"
  local source origins ssh_conf inputs="" args="" row name url branch parts
  source="$(jq -er '.source' "$HOST_FILE")" || die "host.json: missing source"
  [[ "$source" =~ ^(github:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[A-Za-z0-9_./-]+)?|path:/[A-Za-z0-9_./-]+|git\+file:///[A-Za-z0-9_./-]+)$ ]] \
    || die "host.json: unsupported source '$source'"
  origins="$(jq -er '[.origins[]? | select(test("^https://[A-Za-z0-9.:\\[\\]-]+$"))] | map("\"" + . + "\"") | join(" ")' "$HOST_FILE")"

  ssh_conf="# Generated by nixpit-repo; do not edit."
  while IFS= read -r row; do
    name="$(jq -r '.name' <<< "$row")"; url="$(jq -r '.url' <<< "$row")"; branch="$(jq -r '.branch' <<< "$row")"
    validate_name "$name"; validate_url "$url"; validate_branch "$branch"
    parts="$(ssh_parts "$url")"
    if [[ -n "$parts" ]]; then
      read -r _ host port _ <<< "$parts"
      ssh_conf+=$'\n'"Host nixpit-${name}"$'\n'"  HostName ${host}"$'\n'"  Port ${port}"
      ssh_conf+=$'\n'"  IdentityFile ${KEYS_DIR}/${name}.ed25519"$'\n'"  IdentitiesOnly yes"
      ssh_conf+=$'\n'"  UserKnownHostsFile ${SSH_DIR}/known_hosts"$'\n'"  StrictHostKeyChecking accept-new"
    fi
    inputs+="    repo-${name} = { url = \"$(flake_url "$name" "$url" "$branch")\"; flake = false; };"$'\n'
    args+="          \"${name}\" = inputs.repo-${name};"$'\n'
  done < <(jq -c '.[]' "$REPOS_FILE")
  atomic_write "${SSH_DIR}/config" 0600 "$ssh_conf"

  install -d -m 0755 "$FLAKE_DIR"
  atomic_write "${FLAKE_DIR}/flake.nix" 0644 "# Generated by nixpit-repo from ${REPOS_FILE}; do not edit.
{
  inputs = {
    nixpit.url = \"${source}\";
    nixpkgs.follows = \"nixpit/nixpkgs\";
${inputs}  };
  outputs = inputs@{ nixpkgs, nixpit, ... }: {
    nixosConfigurations.nixpit = nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        ${HOST_CONFIG}
        nixpit.nixosModules.default
        (nixpit.lib.repoModule {
${args}        })
        { services.cockpit.allowed-origins = [ ${origins} ]; }
      ];
    };
  };
}"
}

record_status() {
  local target="$1" result="$2" message="$3"
  atomic_write "$STATUS_FILE" 0600 "$(jq -n --arg t "$target" --arg r "$result" --arg m "$message" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{target: $t, result: $r, message: $m, at: $at}')"
}

commit_state() {
  local msg="$1"
  git -C "$FLAKE_DIR" rev-parse --git-dir >/dev/null 2>&1 || git -C "$FLAKE_DIR" init -q
  git -C "$FLAKE_DIR" add flake.nix flake.lock host.json
  git -C "$FLAKE_DIR" -c user.name=NixPit -c user.email=nixpit@localhost \
    commit -q -m "$msg" || true
}

# Lock the given inputs (all inputs if none), rebuild and switch; restore on any failure.
transaction() {
  local label="$1"; shift
  local lock="${FLAKE_DIR}/flake.lock" backup="" had_lock=0
  render
  if [[ -f "$lock" ]]; then
    had_lock=1
    backup="$(mktemp "${lock}.prev.XXXXXX")"
    cp -p "$lock" "$backup"
  fi
  restore() {
    if (( had_lock )); then mv -f "$backup" "$lock"; else rm -f "$lock"; fi
  }

  echo "==> Locking inputs for ${label}"
  # With no inputs named, only lock what changed in flake.nix (e.g. a removed repo);
  # a bare `nix flake update` would also move the platform inputs.
  local lock_cmd=(flake lock)
  (( $# > 0 )) && lock_cmd=(flake update "$@")
  if ! "${NIX[@]}" "${lock_cmd[@]}" --flake "path:${FLAKE_DIR}"; then
    restore; record_status "$label" failed "fetching or locking inputs failed"; die "update of ${label} failed while locking inputs"
  fi
  echo "==> Building"
  if ! "$REBUILD" build --impure --flake "path:${FLAKE_DIR}#nixpit"; then
    restore; record_status "$label" failed "build failed; previous revisions kept"; die "build failed for ${label}; previous flake.lock restored"
  fi
  echo "==> Switching"
  if ! "$REBUILD" switch --impure --flake "path:${FLAKE_DIR}#nixpit"; then
    restore
    echo "==> Switch failed; rolling back to the previous generation" >&2
    "$REBUILD" switch --rollback || true
    record_status "$label" failed "switch failed; rolled back to previous generation"
    die "switch failed for ${label}; rolled back"
  fi
  [[ -n "$backup" ]] && rm -f "$backup"
  commit_state "update ${label}"
  record_status "$label" ok "deployed"
  echo "==> ${label} deployed"
}

# `list` — JSON array of repos with their locked revision and public deploy key.
cmd_list() {
  if [[ -n "$EXTERNAL_REPOS" ]]; then
    jq -c 'to_entries | map({name: .key, url: .value, branch: null, pubkey: "", rev: null, lastModified: null})' <<< "$EXTERNAL_REPOS"
    return
  fi
  ensure_dirs
  local lock='{}' row name pub
  [[ -f "${FLAKE_DIR}/flake.lock" ]] && lock="$(cat "${FLAKE_DIR}/flake.lock")"
  jq -c '.[]' "$REPOS_FILE" | while IFS= read -r row; do
    name="$(jq -r '.name' <<< "$row")"
    pub=""
    [[ -r "${KEYS_DIR}/${name}.ed25519.pub" ]] && pub="$(tr -d '\n' < "${KEYS_DIR}/${name}.ed25519.pub")"
    jq -c --argjson lock "$lock" --arg p "$pub" \
      '(($lock.nodes // {})["repo-" + .name].locked // {}) as $l
       | {name, url, branch, pubkey: $p, rev: ($l.rev // null), lastModified: ($l.lastModified // null)}' <<< "$row"
  done | jq -sc '.'
}

# `status` — last update result, system input revisions and the repo list.
cmd_status() {
  local last='null' system='{}'
  if [[ -n "$EXTERNAL_REPOS" ]]; then
    jq -n --argjson repos "$(cmd_list)" '{external: true, last: null, system: {}, repos: $repos}'
    return
  fi
  [[ -f "$STATUS_FILE" ]] && last="$(cat "$STATUS_FILE")"
  [[ -f "${FLAKE_DIR}/flake.lock" ]] && system="$(jq -c '{nixpit: (.nodes.nixpit.locked // null), nixpkgs: (.nodes[.nodes.nixpit.inputs.nixpkgs // "nixpkgs"].locked // null)}' "${FLAKE_DIR}/flake.lock")"
  jq -n --argjson last "$last" --argjson system "$system" --argjson repos "$(cmd_list)" \
    '{external: false, last: $last, system: $system, repos: $repos}'
}

# `add <name> <url> [branch]` — register a repo and create its deploy key (no deploy yet).
add_locked() {
  local name="$1" url="$2" branch="$3"
  ensure_dirs
  repo_exists "$name" && die "repo '$name' already exists"
  [[ -e "${KEYS_DIR}/${name}.ed25519" ]] || generate_key "$name"
  atomic_write "$REPOS_FILE" 0600 "$(jq --arg n "$name" --arg u "$url" --arg b "$branch" \
    '. + [{name: $n, url: $u, branch: $b}]' "$REPOS_FILE")"
  render
  jq -nc --arg n "$name" --arg u "$url" --arg b "$branch" --arg p "$(tr -d '\n' < "${KEYS_DIR}/${name}.ed25519.pub")" \
    '{name: $n, url: $u, branch: $b, pubkey: $p}'
}

cmd_add() {
  local name="${1:-}" url="${2:-}" branch="${3:-main}"
  [[ -n "$name" && -n "$url" ]] || die "usage: nixpit-repo add <name> <url> [branch]"
  validate_name "$name"; validate_url "$url"; validate_branch "$branch"
  with_lock add_locked "$name" "$url" "$branch"
}

# `remove <name> [--purge]` — unregister a repo; its workloads go away on the next update.
remove_locked() {
  local name="$1" flag="$2"
  ensure_dirs
  repo_exists "$name" || die "unknown repo '$name'"
  atomic_write "$REPOS_FILE" 0600 "$(jq --arg n "$name" 'map(select(.name != $n))' "$REPOS_FILE")"
  [[ "$flag" == "--purge" ]] && rm -f "${KEYS_DIR}/${name}.ed25519" "${KEYS_DIR}/${name}.ed25519.pub"
  render
  echo "Removed ${name}; run 'nixpit-repo update-all' to stop its workloads"
}

cmd_remove() {
  local name="${1:-}" flag="${2:-}"
  [[ -n "$name" ]] || die "usage: nixpit-repo remove <name> [--purge]"
  validate_name "$name"
  [[ -z "$flag" || "$flag" == "--purge" ]] || die "unknown flag '$flag'"
  with_lock remove_locked "$name" "$flag"
}

# `keygen <name>` — rotate a repo's deploy key and print the new public key.
cmd_keygen() {
  local name="${1:-}"
  [[ -n "$name" ]] || die "usage: nixpit-repo keygen <name>"
  validate_name "$name"
  ensure_dirs
  repo_exists "$name" || die "unknown repo '$name'"
  with_lock generate_key "$name"
  cat "${KEYS_DIR}/${name}.ed25519.pub"
}

cmd_pubkey() {
  local name="${1:-}"
  [[ -n "$name" ]] || die "usage: nixpit-repo pubkey <name>"
  validate_name "$name"
  [[ -r "${KEYS_DIR}/${name}.ed25519.pub" ]] || die "no deploy key for '$name'"
  cat "${KEYS_DIR}/${name}.ed25519.pub"
}

# `update <name>...` — fetch the newest commit of each named repo's branch and deploy.
cmd_update() {
  (( $# > 0 )) || die "usage: nixpit-repo update <name>..."
  ensure_dirs
  local inputs=() n
  for n in "$@"; do
    validate_name "$n"
    repo_exists "$n" || die "unknown repo '$n'"
    inputs+=("repo-$n")
  done
  with_lock transaction "$*" "${inputs[@]}"
}

# `update-all` — update every repo input (not the NixPit platform or nixpkgs) and deploy.
cmd_update_all() {
  ensure_dirs
  local inputs=()
  mapfile -t inputs < <(jq -r '.[].name | "repo-" + .' "$REPOS_FILE")
  with_lock transaction "all repos" "${inputs[@]}"
}

# `update-system` — update the NixPit platform input (and with it nixpkgs) and deploy.
cmd_update_system() {
  ensure_dirs
  with_lock transaction "system" nixpit
}

# `rollback` — switch to the previous OS generation and restore the flake.lock committed
# before the last update, so the panel shows the revisions that are running again.
# Volume and VM disk data are not touched.
rollback_locked() {
  "$REBUILD" switch --rollback || { record_status rollback failed "rollback failed"; die "rollback failed"; }
  if git -C "$FLAKE_DIR" rev-parse -q --verify HEAD~1 >/dev/null 2>&1; then
    git -C "$FLAKE_DIR" checkout -q HEAD~1 -- flake.lock
    commit_state "rollback"
  fi
  record_status rollback ok "switched to previous generation"
  echo "==> Rolled back"
}

cmd_rollback() {
  ensure_dirs
  with_lock rollback_locked
}

# `render` — regenerate flake.nix and SSH config without deploying.
cmd_render() {
  with_lock render
  echo "Rendered ${FLAKE_DIR}/flake.nix"
}

# `git-url <name>` — clone URL for a repo (used by nixpit-secrets).
cmd_git_url() {
  local name="${1:-}"
  validate_name "$name"
  repo_exists "$name" || die "unknown repo '$name'"
  git_url "$name" "$(repo_field "$name" url)"
}

sub="${1:-}"
shift || true
if [[ -n "$EXTERNAL_REPOS" && "$sub" != list && "$sub" != status ]]; then
  die "updates are managed by the host's own flake; change and rebuild that flake instead"
fi
case "$sub" in
  list) cmd_list "$@" ;;
  status) cmd_status "$@" ;;
  add) cmd_add "$@" ;;
  remove) cmd_remove "$@" ;;
  keygen) cmd_keygen "$@" ;;
  pubkey) cmd_pubkey "$@" ;;
  update) cmd_update "$@" ;;
  update-all) cmd_update_all "$@" ;;
  update-system) cmd_update_system "$@" ;;
  rollback) cmd_rollback "$@" ;;
  render) cmd_render "$@" ;;
  git-url) cmd_git_url "$@" ;;
  *) die "unknown command '$sub' (expected: list, status, add, remove, keygen, pubkey, update, update-all, update-system, rollback, render, git-url)" ;;
esac
