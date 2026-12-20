// VM Health: per-VM KVM activity from /proc/nixpit_kvmstat (nixpit_kvmstat.ko).
// The module keys records by QEMU process id; libvirt pid files map them to domain names.
// Rates are computed client-side from the difference between two polls.

const $ = id => document.getElementById(id);
const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const PROC = "/proc/nixpit_kvmstat";
const NOISY_FACTOR = 4;      // exits/s this many times the median of other VMs
const NOISY_MIN = 20000;     // and above this absolute rate
let prev = null;             // { t, byPid }

const read = path => cockpit.file(path, { superuser: "try" }).read();
const pct = x => `${(x * 100).toFixed(1)}%`;
const rate = x => (x >= 1000 ? `${(x / 1000).toFixed(1)}k` : x.toFixed(0));

// Map QEMU pid -> libvirt domain name from /run/libvirt/qemu/<domain>.pid.
async function domainNames() {
  const names = {};
  try {
    const list = await cockpit.spawn(["find", "/run/libvirt/qemu", "-maxdepth", "1", "-name", "*.pid"],
      { superuser: "try", err: "ignore" });
    for (const path of list.split("\n").filter(Boolean)) {
      const pid = ((await read(path)) || "").trim();
      if (pid) names[pid] = path.replace(/^.*\//, "").replace(/\.pid$/, "");
    }
  } catch { /* libvirt not running: show process names only */ }
  return names;
}

function median(xs) {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
}

async function poll() {
  let status;
  try {
    status = JSON.parse(await read(`${PROC}/status`));
  } catch {
    $("mod-status").className = "pill pill-err";
    $("mod-status").lastElementChild.textContent = "module not loaded";
    $("vm-rows").innerHTML = `<tr><td colspan="8" class="alert-err">/proc/nixpit_kvmstat is missing. Is <code>services.nixpit.kvmstat.enable</code> on?</td></tr>`;
    return;
  }
  $("mod-status").className = `pill ${status.kvm_loaded ? "pill-ok" : "pill-warn"}`;
  $("mod-status").lastElementChild.textContent = status.kvm_loaded ? `attached · ${status.vms} VMs` : "kvm not loaded";
  $("probes").innerHTML = Object.entries(status.probes).map(([k, on]) =>
    `<span class="pill ${on ? "pill-ok" : "pill-err"}"><span class="dot"></span>${esc(k)}</span>`).join("")
    + (status.dropped ? `<span class="pill pill-warn">${status.dropped} dropped</span>` : "");

  const now = performance.now() / 1000;
  const text = (await read(`${PROC}/vms`)) || "";
  const vms = text.split("\n").filter(l => l.trim()).map(l => JSON.parse(l));
  const names = await domainNames();
  const byPid = Object.fromEntries(vms.map(v => [v.pid, v]));

  const rows = vms.map(v => {
    const p = prev?.byPid[v.pid];
    const dt = prev ? now - prev.t : 0;
    const d = k => (p && dt > 0 ? Math.max(0, v[k] - p[k]) / dt : 0);
    return {
      v, name: names[v.pid] || v.comm,
      guest: d("guest_ns") / 1e9, exits: d("exits"), io: d("pio") + d("mmio"),
      qemu: d("userspace_exits"), halted: d("halt_ns") / 1e9, fresh: !p,
    };
  }).sort((a, b) => b.exits - a.exits);

  const flagged = new Set(rows.filter(r => {
    const others = rows.filter(o => o !== r).map(o => o.exits);
    return r.exits > NOISY_MIN && r.exits > NOISY_FACTOR * Math.max(1, median(others));
  }).map(r => r.v.pid));

  $("vm-rows").innerHTML = rows.length ? rows.map(r => `
    <tr>
      <td><strong>${esc(r.name)}</strong></td>
      <td class="mono">${r.v.pid}</td>
      <td class="mono">${r.fresh ? "…" : pct(r.guest)}</td>
      <td class="mono">${r.fresh ? "…" : rate(r.exits)}</td>
      <td class="mono">${r.fresh ? "…" : rate(r.io)}</td>
      <td class="mono">${r.fresh ? "…" : rate(r.qemu)}</td>
      <td class="mono">${r.fresh ? "…" : pct(r.halted)}</td>
      <td>${flagged.has(r.v.pid) ? '<span class="pill pill-warn"><span class="dot"></span>Noisy</span>' : ""}</td>
    </tr>`).join("") : `<tr><td colspan="8" class="muted">No running KVM guests.</td></tr>`;

  prev = { t: now, byPid };
}

$("btn-reset").onclick = async () => {
  try {
    // /proc files cannot be replaced atomically, so write through tee.
    await cockpit.spawn(["tee", `${PROC}/control`], { superuser: "require", err: "message" }).input("reset\n");
    prev = null;
    poll();
  } catch (e) { alert(e.message || e); }
};

poll();
setInterval(poll, 2000);
