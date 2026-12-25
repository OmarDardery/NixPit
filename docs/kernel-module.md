# nixpit_kvmstat.ko: what each VM keeps doing

## Problem

`top` only shows that some `qemu-system-x86_64` process is busy. It cannot tell whether a VM is doing its own work, pausing all the time, or using slow imitated devices.

KVM already counts these events for every virtual CPU. This module reads those counts, adds them up for each VM, and writes them to the kernel log.

## How it works

| Function | When it runs | What it does |
|---|---|---|
| `nixpit_kvmstat_init` | module is loaded | starts one thread |
| `log_loop` | in that thread | calls `log_all_vms`, sleeps 5 seconds, repeats |
| `log_all_vms` | every 5 seconds | goes through the programs and logs each VM |
| `count_vm` | per program | finds its open virtual CPUs and adds up their counts |
| `is_vcpu` | per open file | says if it is a virtual CPU (`kvm-vcpu:0`, `kvm-vcpu:1`, ...) |
| `nixpit_kvmstat_exit` | module is removed | stops the thread (can take up to 5 seconds) |

Each event is a struct:

```c
struct event {
	const char *name;
	u64 count;
};
```

| Event | KVM counter | Meaning |
|---|---|---|
| `pauses` | `exits` | the VM stopped so KVM could handle something |
| `ports` | `io_exits` | it used an imitated device through a port |
| `devmem` | `mmio_exits` | it used an imitated device through memory |
| `halts` | `halt_exits` | it had nothing to do |

While the open files are read, `task_lock` and the files' `file_lock` are held, so no virtual CPU can disappear halfway.

## Output

```
nixpit_kvmstat: pid=101 pauses=1471
nixpit_kvmstat: pid=101 ports=1019
nixpit_kvmstat: pid=101 devmem=0
nixpit_kvmstat: pid=101 halts=0
```

Read it with `journalctl -k -g nixpit_kvmstat`. The numbers are totals since the VM started. The VM Health panel reads the last 20 seconds of the log, turns the last two totals of each event into a per-second number, and shows one likely diagnosis per VM:

| Status | When |
|---|---|
| Not running | `pauses` did not grow at all: the VM is paused or stuck |
| Old pretend hardware | `ports` + `devmem` over 1000 a second, and over 3 times `halts` |
| Busy doing nothing | `halts` over 1000 a second |
| Greedy: never rests | `halts` under 1 a second while `pauses` is over 100 a second |
| Healthy | anything else |

The limits are ones we picked. They are not measured on real VMs.

## Limitation

The panel trusts the log. We assume no malicious kernel module, or program running as root, prints fake lines that start with `nixpit_kvmstat:`.

## Build and test

- `nix build .#kvmstat` builds against the host's exact `kernelPackages`; `checks.kvmstat-ko` verifies license and vermagic.
- `nix build .#vm-test` boots a NixOS VM, checks that the module's thread runs, and reloads the module. With nested virtualization it also starts a KVM guest and waits for its line in the log. Without `/dev/kvm` that step is skipped.
- The module reads KVM's own structures (`linux/kvm_host.h`), so it must be built against the running kernel. NixOS does that automatically.
