#!/usr/bin/env bash
# nixpit-secrets — SOPS + Age secrets stored encrypted inside workload repositories.
#
# What: Manages the host Age identity and lists/reads/writes `<repo>/secrets/<name>.sops.env`.
#       Writes go through a temporary clone in /run (tmpfs): ensure `.sops.yaml` names the
#       host key, encrypt, verify ciphertext, commit and push. The next `nixpit-repo update`
#       pins that commit and sops-nix decrypts it into RAM at /run/secrets/nixpit/<repo>/<name>.
# Why:  Plaintext never touches Git, the Nix store or persistent disk; the host key stays in
#       /var/lib/nixpit/sops/age and teammates' Age keys in `.sops.yaml` are preserved.

set -euo pipefail

STATE_DIR="${NIXPIT_STATE_DIR:-/var/lib/nixpit}"
WORK_ROOT="${NIXPIT_RUN_DIR:-/run/nixpit}"
AGE_DIR="${STATE_DIR}/sops/age"
KEY_FILE="${AGE_DIR}/keys.txt"
PUB_FILE="${AGE_DIR}/public.key"

# Print error to stderr and abort immediately.
die() {
  echo "nixpit-secrets: $*" >&2
  exit 1
}

# Validate repo/secret names to prevent path traversal into parent directories.
validate_name() {
  local name="$1"
  [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die "invalid name '$name'"
}

# `init` — Ensure 0700 state/runtime directories and generate the host Age key if absent,
# then derive and cache the public `age1...` key for encryption and .sops.yaml rules.
cmd_init() {
  install -d -m 0755 "${STATE_DIR}"
  install -d -m 0700 "${STATE_DIR}/sops" "${AGE_DIR}"
  if [[ ! -s "${KEY_FILE}" ]]; then
    (umask 077 && age-keygen -o "${KEY_FILE}" >/dev/null 2>&1)
  fi
  chmod 0600 "${KEY_FILE}"
  local pub
  pub="$(age-keygen -y "${KEY_FILE}")"
  local tmp
  tmp="$(mktemp "${PUB_FILE}.tmp.XXXXXX")"
  chmod 0644 "$tmp"
  printf '%s\n' "$pub" > "$tmp"
  mv -f "$tmp" "${PUB_FILE}"
  printf '%s\n' "$pub"
}

# `pubkey` — Initialize if needed and print the host Age public key.
cmd_pubkey() {
  cmd_init
}

# Build a .sops.yaml creation_rules document for the given comma-separated Age recipients.
render_sops_yaml() {
  local recipients="$1"
  cat <<YAML
creation_rules:
  - path_regex: secrets/.*\.sops\.(env|ya?ml)$
    age: ${recipients}
YAML
}

# `sops-config` — Output a ready-to-use .sops.yaml snippet targeting this host's Age key.
cmd_sops_config() {
  local pub
  pub="$(cmd_init)"
  render_sops_yaml "$pub"
}

# Ensure `<repo_dir>/.sops.yaml` exists and includes this host's Age public key (preserving
# any teammate Age keys already configured). Prints the comma-separated recipient list.
ensure_repo_sops_yaml() {
  local repo_dir="$1"
  local pub sops_yaml existing recipients
  pub="$(cmd_init)"
  sops_yaml="${repo_dir}/.sops.yaml"

  if [[ -f "$sops_yaml" ]]; then
    existing="$(grep -oE 'age1[0-9a-z]+' "$sops_yaml" || true)"
    recipients="$(printf '%s\n%s\n' "$existing" "$pub" | grep -E '^age1[0-9a-z]+$' | sort -u | paste -sd, -)"
  else
    recipients="$pub"
  fi

  if [[ ! -f "$sops_yaml" ]] || ! grep -qF "$pub" "$sops_yaml"; then
    local tmp
    tmp="$(mktemp "${repo_dir}/.sops.yaml.tmp.XXXXXX")"
    chmod 0644 "$tmp"
    render_sops_yaml "$recipients" > "$tmp"
    mv -f "$tmp" "$sops_yaml"
  fi

  printf '%s\n' "$recipients"
}

# Decrypt `enc_file` using the host Age key and stream dotenv pairs to stdout.
decrypt_to_stdout() {
  local enc_file="$1"
  [[ -r "$enc_file" ]] || die "encrypted secret not found: $enc_file"
  SOPS_AGE_KEY_FILE="${KEY_FILE}" sops -d --input-type dotenv --output-type dotenv "$enc_file"
}

# Read KEY=VALUE dotenv pairs from stdin, encrypt via SOPS+Age for `recipients`, verify SOPS
# ciphertext markers, and atomically write to `out_file` with `mode`.
encrypt_stdin_dotenv() {
  local recipients="$1"
  local out_file="$2"
  local mode="$3"
  local label="$4"

  local workdir tmp_plain tmp_enc count=0
  install -d -m 0700 "$WORK_ROOT"
  workdir="$(mktemp -d "${WORK_ROOT}/plain.XXXXXX")"
  chmod 0700 "$workdir"
  tmp_plain="${workdir}/${label}.env"
  tmp_enc="$(mktemp "${out_file}.tmp.XXXXXX")"
  chmod 0600 "$tmp_enc"

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*=.*$ ]] || {
      rm -rf "$workdir" "$tmp_enc"
      die "invalid dotenv line (expected KEY=VALUE)"
    }
    printf '%s\n' "$line" >> "$tmp_plain"
    count=$((count + 1))
  done

  if [[ "$count" -eq 0 ]]; then
    rm -rf "$workdir" "$tmp_enc"
    die "at least one KEY=VALUE entry is required"
  fi

  if ! SOPS_AGE_KEY_FILE="${KEY_FILE}" sops --encrypt --age "$recipients" --input-type dotenv --output-type dotenv "$tmp_plain" > "$tmp_enc"; then
    rm -rf "$workdir" "$tmp_enc"
    die "sops encryption failed for '$label'"
  fi
  rm -rf "$workdir"

  if ! grep -q 'ENC\[AES256_GCM,' "$tmp_enc" || ! grep -q '^sops_version=' "$tmp_enc"; then
    rm -f "$tmp_enc"
    die "encrypted output failed ciphertext verification for '$label'"
  fi

  chmod "$mode" "$tmp_enc"
  mv -f "$tmp_enc" "$out_file"
}

# Shallow-clone `repo` into a private tmpfs directory; prints the checkout path.
checkout() {
  local repo="$1" url branch dir
  validate_name "$repo"
  url="$(nixpit-repo git-url "$repo")"
  branch="$(nixpit-repo list | jq -er --arg n "$repo" '.[] | select(.name == $n) | .branch')"
  install -d -m 0700 "$WORK_ROOT"
  dir="$(mktemp -d "${WORK_ROOT}/secrets.XXXXXX")"
  if ! git clone -q --depth 1 --branch "$branch" -- "$url" "$dir/repo" >&2; then
    rm -rf "$dir"
    die "could not clone '$repo' (is its deploy key added with write access?)"
  fi
  printf '%s\n' "$dir"
}

# Commit the given paths in a checkout and push them to the repo's branch.
commit_push() {
  local repo_dir="$1" msg="$2"; shift 2
  (( $# == 0 )) || git -C "$repo_dir" add -- "$@"
  if git -C "$repo_dir" diff --cached --quiet; then
    echo "No change to commit"
    return 0
  fi
  git -C "$repo_dir" -c user.name=NixPit -c user.email=nixpit@localhost commit -q -m "$msg"
  git -C "$repo_dir" push -q origin HEAD
}

# `repo-list <repo>` — JSON: encrypted secret names in the repo and those active in RAM.
cmd_repo_list() {
  local repo="${1:-}" names active='[]' has_yaml=false
  [[ -n "$repo" ]] || die "usage: nixpit-secrets repo-list <repo>"
  work="$(checkout "$repo")"
  trap 'rm -rf "$work"' EXIT
  [[ -f "$work/repo/.sops.yaml" ]] && has_yaml=true
  names='[]'
  if [[ -d "$work/repo/secrets" ]]; then
    names="$(find "$work/repo/secrets" -maxdepth 1 -type f -name '*.sops.env' -printf '%f\n' \
      | sed 's/\.sops\.env$//' | sort | jq -R . | jq -sc .)"
  fi
  if [[ -d "/run/secrets/nixpit/${repo}" ]]; then
    active="$(find "/run/secrets/nixpit/${repo}" -maxdepth 1 -type f -printf '%f\n' | sort | jq -R . | jq -sc .)"
  fi
  jq -nc --arg repo "$repo" --arg pub "$(cmd_init)" --argjson y "$has_yaml" --argjson s "$names" --argjson a "$active" \
    '{repo: $repo, agePublicKey: $pub, hasSopsYaml: $y, secrets: $s, active: $a}'
}

# `repo-get <repo> <name>` — print decrypted KEY=VALUE lines from the repo's current branch.
cmd_repo_get() {
  local repo="${1:-}" name="${2:-}"
  [[ -n "$repo" && -n "$name" ]] || die "usage: nixpit-secrets repo-get <repo> <name>"
  validate_name "$name"
  cmd_init >/dev/null
  work="$(checkout "$repo")"
  trap 'rm -rf "$work"' EXIT
  decrypt_to_stdout "$work/repo/secrets/${name}.sops.env"
}

# `repo-set <repo> <name>` — encrypt stdin KEY=VALUE lines into the repo, commit and push.
cmd_repo_set() {
  local repo="${1:-}" name="${2:-}" recipients
  [[ -n "$repo" && -n "$name" ]] || die "usage: nixpit-secrets repo-set <repo> <name>"
  validate_name "$name"
  work="$(checkout "$repo")"
  trap 'rm -rf "$work"' EXIT
  recipients="$(ensure_repo_sops_yaml "$work/repo")"
  install -d -m 0755 "$work/repo/secrets"
  encrypt_stdin_dotenv "$recipients" "$work/repo/secrets/${name}.sops.env" 0644 "$name"
  commit_push "$work/repo" "nixpit: set secret ${name}" .sops.yaml "secrets/${name}.sops.env"
  echo "Pushed ${repo}/secrets/${name}.sops.env; update ${repo} to deploy it"
}

# `repo-delete <repo> <name>` — remove the encrypted file from the repo, commit and push.
cmd_repo_delete() {
  local repo="${1:-}" name="${2:-}"
  [[ -n "$repo" && -n "$name" ]] || die "usage: nixpit-secrets repo-delete <repo> <name>"
  validate_name "$name"
  work="$(checkout "$repo")"
  trap 'rm -rf "$work"' EXIT
  [[ -f "$work/repo/secrets/${name}.sops.env" ]] || die "no secret '${name}' in ${repo}"
  git -C "$work/repo" rm -q -- "secrets/${name}.sops.env"
  commit_push "$work/repo" "nixpit: delete secret ${name}"
  echo "Deleted ${repo}/secrets/${name}.sops.env; update ${repo} to apply"
}

sub="${1:-}"
shift || true
case "$sub" in
  init) cmd_init "$@" ;;
  pubkey) cmd_pubkey "$@" ;;
  sops-config) cmd_sops_config "$@" ;;
  repo-list) cmd_repo_list "$@" ;;
  repo-get) cmd_repo_get "$@" ;;
  repo-set) cmd_repo_set "$@" ;;
  repo-delete) cmd_repo_delete "$@" ;;
  *) die "unknown command '$sub' (expected: init, pubkey, sops-config, repo-list, repo-get, repo-set, repo-delete)" ;;
esac
