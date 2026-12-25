// VM Health: reads our module's lines from the Linux log and says how each VM is doing.
// A line looks like this:  nixpit_kvmstat: pid=101 ports=1471
// The number is the total since the VM started. To get "per second", take the
// newer total minus the older one, and divide by the seconds between them.

// libvirt writes each VM's process id in /run/libvirt/qemu/<name>.pid
async function vmName(pid) {
  try {
    const file = await cockpit.spawn(["sh", "-c", "grep -lx " + pid + " /run/libvirt/qemu/*.pid"],
      { superuser: "try", err: "ignore" });
    return file.trim().split("/").pop().replace(".pid", "");
  } catch {
    return "VM " + pid;
  }
}

// Our guess, from how many times a second each thing happens.
// We picked these limits ourselves; they are not measured on real VMs.
function diagnose(vm) {
  // a VM that is running always makes KVM step in now and then; never means it stopped
  if (vm.pauses === 0) return "Not running";
  const devices = vm.ports + vm.devmem;
  // every wake-up also touches a device a little, so compare the two
  if (devices > 1000 && devices > 3 * vm.halts) return "Old pretend hardware";
  if (vm.halts > 1000) return "Busy doing nothing";
  if (vm.halts < 1 && vm.pauses > 100) return "Greedy: never rests";   // running, never idle
  return "Healthy";
}

async function update() {
  // the kernel log of the last 20 seconds
  const log = await cockpit.spawn(["journalctl", "-k", "-q", "--no-pager", "-o", "short-unix", "--since", "-20s"],
    { superuser: "try" });

  const vms = {};      // vms[pid] = how much each event grows per second
  const older = {};    // the line before, for each pid and event
  for (const line of log.split("\n")) {
    const found = line.match(/^(\S+) .*nixpit_kvmstat: pid=(\d+) (\w+)=(\d+)$/);
    if (found === null) continue;       // not one of our lines

    const time = Number(found[1]);
    const pid = found[2];
    const event = found[3];
    const total = Number(found[4]);

    if (!vms[pid]) vms[pid] = {};
    const old = older[pid + event];
    if (old) vms[pid][event] = (total - old.total) / (time - old.time);
    older[pid + event] = { time, total };
  }

  const table = document.getElementById("vm-rows");
  table.innerHTML = "";
  for (const pid in vms) {
    const name = await vmName(pid);
    const row = table.insertRow();
    row.insertCell().textContent = name;
    // halts is the last line logged for a VM, so by then we have them all
    const status = vms[pid].halts === undefined ? "Checking…" : diagnose(vms[pid]);
    const color = status === "Healthy" ? "pill-ok" : "pill-warn";
    row.insertCell().innerHTML = `<span class="pill ${color}">${status}</span>`;
  }

  if (table.rows.length === 0) {
    const cell = table.insertRow().insertCell();
    cell.colSpan = 2;
    cell.textContent = "No running VMs, or the module is not loaded.";
  }
}

update();
setInterval(update, 5000);
