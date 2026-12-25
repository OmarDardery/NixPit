#!/usr/bin/env bash
# tests/cli.sh — end-to-end tests for nixpit-repo and nixpit-secrets without touching a host.
#
# Uses local bare Git repos as workload repos, a dummy platform flake (no network), and a
# stub nixos-rebuild that records calls and can be told to fail. Requires nixpit-repo and
# nixpit-secrets on PATH, plus git, jq, sops, age, flock and nix.
set -euo pipefail
[[ -n "${TRACE:-}" ]] && set -x

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export NIXPIT_STATE_DIR="$T/state" NIXPIT_FLAKE_DIR="$T/etc" NIXPIT_LOCK_FILE="$T/run/lock"
export NIXPIT_RUN_DIR="$T/run" NIXPIT_HOST_CONFIG="$T/configuration.nix" NIXPIT_LOCK_TIMEOUT=2
export NIXPIT_REBUILD="$T/rebuild"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.defaultBranch GIT_CONFIG_VALUE_0=main

pass() { printf 'ok - %s\n' "$*"; }
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
expect_fail() { if "$@" >/dev/null 2>&1; then fail "expected failure: $*"; fi; }
locked_rev() { jq -r '.nodes["repo-lab"].locked.rev' "$T/etc/flake.lock"; }
remote_rev() { git -C "$T/remote.git" rev-parse main; }

# Stub nixos-rebuild: logs arguments; fails a phase when $T/fail-<phase> exists.
cat > "$T/rebuild" <<EOF
#!$(command -v bash)
echo "\$*" >> "$T/rebuild.log"
[[ ! -e "$T/fail-\$1" ]]
EOF
chmod +x "$T/rebuild"

# Dummy platform flake with its own nixpkgs input, mirroring `nixpkgs.follows = "nixpit/nixpkgs"`.
mkflake() { mkdir -p "$1"; printf '%s\n' "$2" > "$1/flake.nix"; git -C "$1" init -q; git -C "$1" add flake.nix; git -C "$1" commit -qm init; }
mkflake "$T/fakepkgs" '{ outputs = _: { lib = {}; }; }'
mkflake "$T/platform" "{ inputs.nixpkgs.url = \"git+file://$T/fakepkgs\"; outputs = _: {}; }"
mkdir -p "$T/etc"
jq -n --arg s "git+file://$T/platform" '{source: $s, origins: ["https://192.0.2.10:9090", "https://bad origin"]}' > "$T/etc/host.json"

# Workload repo.
git init -q --bare "$T/remote.git"
git clone -q "$T/remote.git" "$T/seed" 2>/dev/null
printf '{ ... }: { services.nixpit.workloads.containers.web.image = "nginx:alpine"; }\n' > "$T/seed/workloads.nix"
git -C "$T/seed" add workloads.nix && git -C "$T/seed" commit -qm init && git -C "$T/seed" push -q origin HEAD:main
commit_remote() { echo "$1" > "$T/seed/note"; git -C "$T/seed" add note; git -C "$T/seed" commit -qm "$1"; git -C "$T/seed" push -q origin HEAD:main; }

# --- validation ---
expect_fail nixpit-repo add '../x' "file://$T/remote.git"
expect_fail nixpit-repo add bad.name "file://$T/remote.git"
expect_fail nixpit-repo add x 'git@host:p";rm -rf /'
expect_fail nixpit-repo add x "file://$T/remote.git" 'a..b'
pass "rejects invalid names, urls and branches"

# --- add + render ---
out="$(nixpit-repo add lab "file://$T/remote.git" main)"
jq -e '.pubkey | startswith("ssh-ed25519 ")' <<< "$out" >/dev/null || fail "add prints pubkey"
[[ "$(stat -c %a "$T/state/keys/lab.ed25519")" == 600 ]] || fail "private key mode"
expect_fail nixpit-repo add lab "file://$T/remote.git"
grep -q "repo-lab = { url = \"git+file://$T/remote.git?ref=main\"; flake = false; };" "$T/etc/flake.nix" || fail "flake input rendered"
grep -q '"https://192.0.2.10:9090"' "$T/etc/flake.nix" || fail "origin rendered"
grep -q 'bad origin' "$T/etc/flake.nix" && fail "invalid origin filtered"
nixpit-repo add gh 'git@github.com:example/homelab.git' main >/dev/null
grep -q 'url = "git+ssh://git@nixpit-gh/example/homelab.git?ref=main"' "$T/etc/flake.nix" || fail "ssh alias url"
grep -q "IdentityFile $T/state/keys/gh.ed25519" "$T/state/ssh/config" || fail "ssh config identity"
grep -q 'HostName github.com' "$T/state/ssh/config" || fail "ssh config host"
nixpit-repo remove gh --purge >/dev/null
grep -q repo-gh "$T/etc/flake.nix" && fail "removed repo still rendered"
[[ ! -e "$T/state/keys/gh.ed25519" ]] || fail "purge removes key"
pass "add/remove render flake inputs and SSH aliases"

# --- update deploys and pins ---
nixpit-repo update lab >/dev/null
[[ "$(locked_rev)" == "$(remote_rev)" ]] || fail "update pins remote HEAD"
grep -q "^build --impure --flake path:$T/etc#nixpit" "$T/rebuild.log" || fail "build called"
grep -q "^switch --impure --flake path:$T/etc#nixpit" "$T/rebuild.log" || fail "switch called"
jq -e '.last.result == "ok"' <(nixpit-repo status) >/dev/null || fail "status ok"
git -C "$T/etc" log --oneline | grep -q 'update lab' || fail "state committed"
nixpit-repo list | jq -e --arg r "$(remote_rev)" '.[0].rev == $r' >/dev/null || fail "list shows rev"
pass "update pins the branch head, builds, switches and records history"

commit_remote second
old="$(locked_rev)"
nixpit-repo update-all >/dev/null
[[ "$(locked_rev)" == "$(remote_rev)" && "$(locked_rev)" != "$old" ]] || fail "update-all moves repo"
jq -e '.nodes.nixpit.locked.rev' "$T/etc/flake.lock" >/dev/null
pass "update-all advances repo inputs"

# --- failures restore the previous lock ---
commit_remote third
good="$(locked_rev)"
touch "$T/fail-build"
expect_fail nixpit-repo update lab
[[ "$(locked_rev)" == "$good" ]] || fail "build failure restores lock"
jq -e '.last.result == "failed"' <(nixpit-repo status) >/dev/null || fail "status failed"
rm "$T/fail-build"; touch "$T/fail-switch"
expect_fail nixpit-repo update lab
[[ "$(locked_rev)" == "$good" ]] || fail "switch failure restores lock"
grep -q '^switch --rollback' "$T/rebuild.log" || fail "switch failure rolls back"
rm "$T/fail-switch"
pass "build and switch failures keep the previous revisions"

# --- rollback restores the previously deployed lock ---
before="$(locked_rev)"
nixpit-repo update lab >/dev/null
[[ "$(locked_rev)" == "$(remote_rev)" ]] || fail "update after failures"
nixpit-repo rollback >/dev/null
[[ "$(locked_rev)" == "$before" ]] || fail "rollback restores previous lock"
[[ "$(tail -n1 "$T/rebuild.log")" == "switch --rollback" ]] || fail "rollback switches generation"
pass "rollback switches generation and restores the previous lock"

# --- lock serializes operations ---
install -d "$T/run"
( exec 9>"$T/run/lock"; flock 9; sleep 4 ) &
sleep 0.5
expect_fail nixpit-repo update lab
wait
pass "concurrent operation is refused while the lock is held"

# --- secrets live encrypted in the repo ---
export NIXPIT_STATE_DIR
pub="$(nixpit-secrets pubkey)"
[[ "$pub" == age1* ]] || fail "age pubkey"
printf 'API_TOKEN=s3cret-v1\nDB_URL=postgres://db\n' | nixpit-secrets repo-set lab web >/dev/null
git -C "$T/seed" pull -q origin main
[[ -f "$T/seed/secrets/web.sops.env" ]] || fail "secret pushed"
grep -q 's3cret-v1' "$T/seed/secrets/web.sops.env" && fail "plaintext pushed"
grep -q "$pub" "$T/seed/.sops.yaml" || fail ".sops.yaml has host key"
nixpit-secrets repo-get lab web | grep -qx 'API_TOKEN=s3cret-v1' || fail "repo-get decrypts"
nixpit-secrets repo-list lab | jq -e '.secrets == ["web"] and .hasSopsYaml' >/dev/null || fail "repo-list"
expect_fail sh -c "printf 'not a dotenv line\n' | nixpit-secrets repo-set lab web"
nixpit-secrets repo-delete lab web >/dev/null
nixpit-secrets repo-list lab | jq -e '.secrets == []' >/dev/null || fail "repo-delete"
[[ -z "$(find "$T/run" -mindepth 1 -maxdepth 1 -type d)" ]] || fail "temporary clones cleaned up"
pass "secrets are encrypted, pushed, readable, deletable and leave no plaintext behind"

# --- external mode: the host's own flake owns updates ---
ext() { NIXPIT_EXTERNAL_REPOS='{"showcase":"/nix/store/x-showcase"}' NIXPIT_STATE_DIR="$T/ext-state" NIXPIT_FLAKE_DIR="$T/ext-etc" "$@"; }
calls="$(wc -l < "$T/rebuild.log")"
ext nixpit-repo status | jq -e '.external and .last == null and (.repos | map(.name)) == ["showcase"] and .repos[0].url == "/nix/store/x-showcase"' >/dev/null || fail "external status"
ext nixpit-repo list | jq -e 'length == 1' >/dev/null || fail "external list"
for c in "add x file://$T/remote.git" "remove showcase" "keygen showcase" "update showcase" update-all update-system rollback render "git-url showcase"; do
  # shellcheck disable=SC2086
  expect_fail ext nixpit-repo $c
done
msg="$(ext nixpit-repo update-all 2>&1 || true)"
[[ "$msg" == *"host's own flake"* ]] || fail "external refusal explains why"
[[ ! -e "$T/ext-state" && ! -e "$T/ext-etc" ]] || fail "external mode writes no state"
[[ "$(wc -l < "$T/rebuild.log")" == "$calls" ]] || fail "external mode never rebuilds"
jq -e '.external == false' <(nixpit-repo status) >/dev/null || fail "normal mode is not external"
pass "external mode is read-only and lists the host flake's repos"

echo "all CLI tests passed"
