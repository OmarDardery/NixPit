# nixpit_kvmstat.ko — per-VM KVM accounting

## Problem

On a home-server hypervisor, `top` only shows that some `qemu-system-x86_64` process is busy. It cannot tell whether a VM is doing useful guest work, constantly trapping into the hypervisor (VM exits), hammering emulated devices, or just idling in `HLT`. KVM exposes tracepoints for exactly these events, but using them normally means running ftrace or perf by hand.

`nixpit_kvmstat` attaches to those tracepoints permanently and cheaply, keeps per-VM counters in the kernel, and exposes them to the Cockpit **VM Health** panel.

## What is measured (per QEMU process = per VM)

| Field | Tracepoint (pinned kernel 6.18) | Meaning |
|---|---|---|
| `exits` | `kvm_exit(vcpu, isa)` | VM exits: the CPU left guest mode and trapped into KVM |
| `guest_ns` | `kvm_entry` → `kvm_exit` | Time spent executing guest code |
| `pio`, `mmio` | `kvm_pio`, `kvm_mmio` | Emulated port-I/O and MMIO accesses (legacy/emulated devices) |
| `userspace_exits` | `kvm_userspace_exit(reason, errno)` | Exits KVM could not handle itself and passed to QEMU |
| `halts`, `halt_polls`, `halt_ns` | `kvm_vcpu_wakeup(ns, waited, valid)` | vCPU idle time; whether it blocked or was satisfied by halt-polling |

## Design (OS concepts used)

- **Loadable module + tracepoints.** KVM is itself a module (`kvm.ko`), and only some of its tracepoints are exported. `register_tracepoint_module_notifier()` calls back for `kvm.ko` (immediately if it is already loaded). The module walks `mod->tracepoints_ptrs`, attaches `tracepoint_probe_register()` probes by name, and detaches them in `MODULE_STATE_GOING` before `kvm.ko` disappears.
- **Process/thread model.** Each vCPU is a QEMU thread, so inside a probe `current->tgid` is the VM. No KVM-internal structs are dereferenced, so the module does not depend on `struct kvm` layout.
- **Per-CPU data and preemption.** `kvm_entry` stores `local_clock()` in a per-CPU variable. KVM enters the guest with preemption and interrupts disabled, so the matching `kvm_exit` runs on the same CPU and `exit - entry` is the guest run time.
- **Concurrency.** Records live in an RCU hash table (`hash_add_rcu`, `hash_for_each_possible_rcu`): the hot path is lock-free, counters are `atomic64_t`, a spinlock (irqsave, since probes may run with IRQs off) serializes only inserts and removals, allocation uses `GFP_ATOMIC`, and removal uses `kfree_rcu`. On unload, probes are unregistered, `tracepoint_synchronize_unregister()` waits for running probes, and `rcu_barrier()` waits for pending frees.
- **Lifecycle.** Records of exited QEMU processes are pruned when `/proc/nixpit_kvmstat/vms` is read. The table is capped at 256 VMs; overflow is counted in `dropped`.

## Interface

```
/proc/nixpit_kvmstat/status   0444  {"module":"nixpit_kvmstat","kvm_loaded":true,"vms":2,"dropped":0,"probes":{"kvm_entry":true,...}}
/proc/nixpit_kvmstat/vms      0444  one JSON object per VM: pid, comm, exits, guest_ns, pio, mmio, userspace_exits, halts, halt_polls, halt_ns
/proc/nixpit_kvmstat/control  0200  write "reset" to clear all counters
```

The VM Health panel polls every 2 s, maps pids to libvirt domain names via `/run/libvirt/qemu/<domain>.pid`, shows rates, and marks a VM **Noisy** when its exit rate is above 20k/s and 4× the median of the other VMs.

## Build and test

- `nix build .#kvmstat` builds against the host's exact `kernelPackages`; `checks.kvmstat-ko` verifies license and vermagic.
- `nix build .#vm-test` boots a NixOS VM, checks that the probes attach, writes to `control`, and reloads the module. With nested virtualization, it starts a real KVM guest and asserts that its pid has non-zero `exits` and `guest_ns` and is pruned after the guest exits. Without `/dev/kvm`, that step is skipped and the log says so.
- Probe signatures must match the pinned kernel's `TP_PROTO`. Re-check `arch/x86/kvm/trace.h` and `include/trace/events/kvm.h` when the kernel moves.
