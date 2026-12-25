// NixPit Cockpit panel: list workload repos, update one/all/the platform, manage repo secrets.
// Every action is an argument-vector call to `nixpit-repo` or `nixpit-secrets` (no shell),
// which hold the host-wide lock and restore the previous flake.lock on failure.

const $ = id => document.getElementById(id);
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const NAME_RE = /^[a-zA-Z0-9][a-zA-Z0-9_-]*$/;
const logsEl = $("logs");
let repos = [];
let busy = false;
let external = false;

function toast(msg, kind = "") {
  const el = document.createElement("div");
  el.className = `toast ${kind ? `toast-${kind}` : ""}`;
  el.textContent = msg;
  $("toasts").appendChild(el);
  setTimeout(() => el.remove(), 3000);
}

const log = m => { logsEl.textContent += m; logsEl.scrollTop = logsEl.scrollHeight; };
const short = rev => (rev ? rev.slice(0, 10) : "—");
const when = ts => (ts ? new Date(ts * 1000).toLocaleString() : "");

// Disable every action button while an operation runs; the backend lock is the real guard.
function setBusy(state) {
  busy = state;
  document.querySelectorAll("button:not(#btn-clear)").forEach(b => { b.disabled = state; });
}

// Return stdout of a privileged command (throws with its combined output on failure).
const capture = (cmd, input) => {
  const proc = cockpit.spawn(cmd, { superuser: "require", err: "message" });
  if (input !== undefined) proc.input(input);
  return proc;
};

// Run a long operation, streaming its output into the log pane.
async function run(cmd, { input, label } = {}) {
  if (busy) { toast("Another operation is running", "err"); return false; }
  setBusy(true);
  log(`\n$ ${cmd.join(" ")}\n`);
  try {
    const proc = cockpit.spawn(cmd, { superuser: "require", err: "out" });
    if (input !== undefined) proc.input(input);
    await proc.stream(log);
    toast(`${label || cmd[1]} succeeded`, "ok");
    return true;
  } catch (e) {
    log(`\n✖ ${e.message || e}\n`);
    toast(`${label || cmd[1]} failed`, "err");
    return false;
  } finally {
    setBusy(false);
    refresh();
  }
}

// On a host deployed from its own flake, hide everything that only NixPit's own flake can do.
function showMode() {
  $("external-note").hidden = !external;
  document.querySelectorAll(".self-managed").forEach(el => { el.style.display = external ? "none" : ""; });
}

function renderRepos() {
  const body = $("repo-rows");
  if (external) {
    body.innerHTML = repos.map(r => `
      <tr>
        <td><strong>${esc(r.name)}</strong></td>
        <td class="mono">${esc(r.url)}</td>
        <td colspan="3" class="muted">set by the host flake</td>
      </tr>`).join("") || `<tr><td colspan="5" class="muted">The host flake loads no repositories.</td></tr>`;
    return;
  }
  if (!repos.length) {
    body.innerHTML = `<tr><td colspan="5" class="muted">No repositories yet. Add one below, give its deploy key read access (write access to edit secrets), then click Update.</td></tr>`;
  } else {
    body.innerHTML = repos.map((r, i) => `
      <tr>
        <td><strong>${esc(r.name)}</strong></td>
        <td class="mono">${esc(r.url)}</td>
        <td class="mono">${esc(r.branch)}</td>
        <td class="mono" title="${esc(r.rev || "")}">${r.rev ? `${esc(short(r.rev))} <span class="muted">${esc(when(r.lastModified))}</span>` : '<span class="muted">not deployed</span>'}</td>
        <td class="row">
          <button class="sm primary" data-act="update" data-i="${i}">Update</button>
          <button class="sm" data-act="key" data-i="${i}">Deploy key</button>
          <button class="sm danger" data-act="remove" data-i="${i}">Remove</button>
        </td>
      </tr>`).join("");
  }
  const sel = $("sec-repo");
  const prev = sel.value;
  sel.innerHTML = repos.map(r => `<option value="${esc(r.name)}">${esc(r.name)}</option>`).join("");
  if (repos.some(r => r.name === prev)) sel.value = prev;
}

async function refresh() {
  try {
    const st = JSON.parse(await capture(["nixpit-repo", "status"]));
    repos = st.repos || [];
    external = st.external === true;
    showMode();
    renderRepos();
    const last = st.last;
    if (external) {
      $("last-status").lastElementChild.textContent = "host flake";
    } else {
      const pill = $("last-status");
      pill.className = `pill ${!last ? "" : last.result === "ok" ? "pill-ok" : "pill-err"}`;
      pill.lastElementChild.textContent = !last ? "never updated" : last.result === "ok" ? "deployed" : "last update failed";
      $("stat-last").textContent = last ? `${last.target}: ${last.message} (${new Date(last.at).toLocaleString()})` : "—";
      $("stat-platform").textContent = short(st.system?.nixpit?.rev);
      $("stat-nixpkgs").textContent = short(st.system?.nixpkgs?.rev);
    }
  } catch (e) {
    $("repo-rows").innerHTML = `<tr><td colspan="5" class="alert-err">${esc(e.message || e)}</td></tr>`;
  }
  try {
    const gen = await capture(["readlink", "/nix/var/nix/profiles/system"]);
    $("stat-gen").textContent = gen.trim().replace(/^system-|-link$/g, "");
  } catch { $("stat-gen").textContent = "?"; }
}

$("repo-rows").addEventListener("click", async ev => {
  const btn = ev.target.closest("button[data-act]");
  if (!btn) return;
  const repo = repos[Number(btn.dataset.i)];
  if (!repo) return;
  if (btn.dataset.act === "update") {
    await run(["nixpit-repo", "update", repo.name], { label: `Update ${repo.name}` });
  } else if (btn.dataset.act === "key") {
    log(`\nDeploy key for ${repo.name} (add it to the repo; enable write access to edit secrets here):\n${repo.pubkey}\n`);
    try { await navigator.clipboard.writeText(repo.pubkey); toast("Deploy key copied", "ok"); } catch { toast("Key shown in output", "ok"); }
  } else if (btn.dataset.act === "remove") {
    if (!confirm(`Remove ${repo.name}? Its workloads stop on the next Update all. Volume data is kept.`)) return;
    await run(["nixpit-repo", "remove", repo.name], { label: `Remove ${repo.name}` });
  }
});

$("btn-add").onclick = async () => {
  const name = $("add-name").value.trim(), url = $("add-url").value.trim(), branch = $("add-branch").value.trim() || "main";
  if (!NAME_RE.test(name)) { toast("Name: letters, digits, - and _ only", "err"); return; }
  if (!url) { toast("Git URL is required", "err"); return; }
  try {
    const out = JSON.parse(await capture(["nixpit-repo", "add", name, url, branch]));
    $("add-result").innerHTML = `Added <strong>${esc(out.name)}</strong>. Add this deploy key to the repository, then click <strong>Update</strong>:<pre>${esc(out.pubkey)}</pre>`;
    $("add-name").value = ""; $("add-url").value = "";
    toast("Repository added", "ok");
  } catch (e) {
    toast(e.message || "Add failed", "err");
  }
  refresh();
};

$("btn-update-all").onclick = () => run(["nixpit-repo", "update-all"], { label: "Update all" });
$("btn-update-system").onclick = () => {
  if (confirm("Update the NixPit platform and nixpkgs, rebuild and switch?")) run(["nixpit-repo", "update-system"], { label: "Update system" });
};
$("btn-rollback").onclick = () => {
  if (confirm("Switch to the previous OS generation? This does not restore container or VM data.")) run(["nixpit-repo", "rollback"], { label: "Rollback" });
};
$("btn-clear").onclick = () => { logsEl.textContent = ""; };

// ---- Secrets ----

const secretName = () => $("sec-new").value.trim() || $("sec-name").value;

$("btn-sec-load").onclick = async () => {
  const repo = $("sec-repo").value;
  if (!repo) return;
  try {
    const info = JSON.parse(await capture(["nixpit-secrets", "repo-list", repo]));
    $("sec-name").innerHTML = info.secrets.map(s => `<option>${esc(s)}</option>`).join("") || "<option value=''>(none)</option>";
    $("sec-key").textContent = `Host Age key: ${info.agePublicKey}`;
    $("sec-body").value = "";
    if (info.secrets.length) $("sec-body").value = await capture(["nixpit-secrets", "repo-get", repo, info.secrets[0]]);
  } catch (e) { toast(e.message || "Could not load secrets", "err"); }
};

$("sec-name").onchange = async () => {
  const repo = $("sec-repo").value, name = $("sec-name").value;
  if (!repo || !name) return;
  try { $("sec-body").value = await capture(["nixpit-secrets", "repo-get", repo, name]); }
  catch (e) { toast(e.message || "Could not decrypt", "err"); }
};

$("btn-sec-save").onclick = async () => {
  const repo = $("sec-repo").value, name = secretName();
  if (!repo || !NAME_RE.test(name || "")) { toast("Choose a repo and a valid secret name", "err"); return; }
  const ok = await run(["nixpit-secrets", "repo-set", repo, name], { input: $("sec-body").value, label: `Secret ${name}` });
  if (ok) await run(["nixpit-repo", "update", repo], { label: `Update ${repo}` });
};

$("btn-sec-delete").onclick = async () => {
  const repo = $("sec-repo").value, name = $("sec-name").value;
  if (!repo || !name || !confirm(`Delete secret ${name} from ${repo}?`)) return;
  const ok = await run(["nixpit-secrets", "repo-delete", repo, name], { label: `Delete ${name}` });
  if (ok) await run(["nixpit-repo", "update", repo], { label: `Update ${repo}` });
};

refresh();
