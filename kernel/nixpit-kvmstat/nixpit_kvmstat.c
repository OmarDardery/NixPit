// SPDX-License-Identifier: GPL-2.0
/*
 * nixpit_kvmstat.ko — per-VM KVM activity accounting for the NixPit hypervisor.
 *
 * What: Counts, for every KVM virtual machine (one QEMU process), how often its
 *       vCPUs leave the guest (VM exits), how long they run inside the guest, how
 *       many port-I/O, MMIO and userspace exits they cause, and how long they sit
 *       halted. Results are exposed as JSON lines in /proc/nixpit_kvmstat/vms so
 *       the Cockpit "VM Health" panel can show which VM is burning host CPU or
 *       hammering emulated devices ("noisy neighbour" detection).
 *
 * How:  KVM's tracepoints live in kvm.ko, and only some are exported, so the
 *       module registers a tracepoint module notifier. When kvm.ko is (or already
 *       was) loaded, it walks that module's tracepoint table, attaches probes by
 *       name, and detaches them before kvm.ko goes away. Probes run in the vCPU
 *       thread, so `current->tgid` identifies the VM. Guest run time is measured
 *       between kvm_entry and kvm_exit with a per-CPU timestamp: the vCPU cannot
 *       migrate between the two because KVM enters the guest with preemption and
 *       interrupts disabled. Per-VM records live in an RCU hash table so the hot
 *       path never takes a lock; records of exited processes are pruned on read.
 *
 * Why:  `top` only shows that qemu is busy; this shows why (exits vs. halts vs.
 *       I/O) per VM, without enabling ftrace globally or running perf.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/atomic.h>
#include <linux/hashtable.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/percpu.h>
#include <linux/pid.h>
#include <linux/proc_fs.h>
#include <linux/rcupdate.h>
#include <linux/sched.h>
#include <linux/sched/clock.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/tracepoint.h>
#include <linux/uaccess.h>

MODULE_LICENSE("GPL");
MODULE_AUTHOR("NixPit");
MODULE_DESCRIPTION("NixPit per-VM KVM exit, halt and guest-time accounting");
MODULE_VERSION("2.0.0");

#define KVMSTAT_VERSION "2.0.0"
#define KVMSTAT_HASH_BITS 6
#define KVMSTAT_MAX_VMS 256

/* One record per VM (QEMU process). Counters are atomic: vCPUs run concurrently. */
struct vm_stat {
	struct hlist_node node;
	struct rcu_head rcu;
	pid_t tgid;
	char comm[TASK_COMM_LEN];
	atomic64_t exits;        /* VM exits (kvm_exit) */
	atomic64_t guest_ns;     /* time spent in guest mode (kvm_entry -> kvm_exit) */
	atomic64_t pio;          /* port I/O exits handled by KVM (kvm_pio) */
	atomic64_t mmio;         /* MMIO accesses (kvm_mmio) */
	atomic64_t uexits;       /* exits forwarded to QEMU (kvm_userspace_exit) */
	atomic64_t halts;        /* halt wakeups after actually blocking */
	atomic64_t polls;        /* halt wakeups satisfied by halt-polling */
	atomic64_t halt_ns;      /* time spent halted or polling */
};

static DEFINE_HASHTABLE(vm_table, KVMSTAT_HASH_BITS);
static DEFINE_SPINLOCK(vm_lock);       /* serializes inserts and removals only */
static unsigned int vm_count;
static atomic64_t dropped = ATOMIC64_INIT(0);
static DEFINE_PER_CPU(u64, entry_ts);  /* guest entry time of the vCPU on this CPU */

/* Find the record for `tgid` (caller holds the RCU read lock). */
static struct vm_stat *vm_find(pid_t tgid)
{
	struct vm_stat *vs;

	hash_for_each_possible_rcu(vm_table, vs, node, tgid)
		if (vs->tgid == tgid)
			return vs;
	return NULL;
}

/*
 * Return the record for the current task's VM, creating it on first use.
 * Caller holds the RCU read lock; the record stays valid until it drops it.
 * Runs in tracepoint context (possibly with interrupts off), hence GFP_ATOMIC
 * and a spinlock with irqsave. Fails soft: a full table only bumps `dropped`.
 */
static struct vm_stat *vm_current(void)
{
	pid_t tgid = task_tgid_nr(current);
	struct vm_stat *vs, *found;
	unsigned long flags;

	vs = vm_find(tgid);
	if (likely(vs))
		return vs;

	vs = kzalloc(sizeof(*vs), GFP_ATOMIC);
	if (!vs) {
		atomic64_inc(&dropped);
		return NULL;
	}
	vs->tgid = tgid;
	get_task_comm(vs->comm, current->group_leader);

	spin_lock_irqsave(&vm_lock, flags);
	found = vm_find(tgid);           /* another vCPU may have raced us */
	if (!found && vm_count < KVMSTAT_MAX_VMS) {
		hash_add_rcu(vm_table, &vs->node, tgid);
		vm_count++;
		found = vs;
		vs = NULL;
	}
	spin_unlock_irqrestore(&vm_lock, flags);

	if (vs) {                         /* lost the race or table full */
		kfree(vs);
		if (!found)
			atomic64_inc(&dropped);
	}
	return found;
}

/* ---- Tracepoint probes: signatures must match the pinned kernel's TP_PROTO. ----
 * Each probe holds rcu_read_lock() while it touches a record, so a concurrent
 * reset or prune (which frees with kfree_rcu) cannot free it underneath us.
 */

/* Add `n` to counter `field` of the current VM's record. */
#define VM_ADD(field, n)					\
	do {							\
		struct vm_stat *__vs;				\
		rcu_read_lock();				\
		__vs = vm_current();				\
		if (__vs)					\
			atomic64_add((n), &__vs->field);	\
		rcu_read_unlock();				\
	} while (0)

/* arch/x86/kvm/trace.h: kvm_entry(struct kvm_vcpu *vcpu, bool force_immediate_exit) */
static void probe_entry(void *data, void *vcpu, bool force_immediate_exit)
{
	this_cpu_write(entry_ts, local_clock());
}

/* arch/x86/kvm/trace.h: kvm_exit(struct kvm_vcpu *vcpu, u32 isa) */
static void probe_exit(void *data, void *vcpu, u32 isa)
{
	u64 start = this_cpu_read(entry_ts);
	struct vm_stat *vs;

	this_cpu_write(entry_ts, 0);
	rcu_read_lock();
	vs = vm_current();
	if (vs) {
		atomic64_inc(&vs->exits);
		if (start)
			atomic64_add(local_clock() - start, &vs->guest_ns);
	}
	rcu_read_unlock();
}

/* arch/x86/kvm/trace.h: kvm_pio(rw, port, size, count, data) */
static void probe_pio(void *data, unsigned int rw, unsigned int port,
		      unsigned int size, unsigned int count, const void *val)
{
	VM_ADD(pio, 1);
}

/* include/trace/events/kvm.h: kvm_mmio(int type, int len, u64 gpa, void *val) */
static void probe_mmio(void *data, int type, int len, u64 gpa, void *val)
{
	VM_ADD(mmio, 1);
}

/* include/trace/events/kvm.h: kvm_userspace_exit(__u32 reason, int errno) */
static void probe_uexit(void *data, __u32 reason, int err)
{
	VM_ADD(uexits, 1);
}

/* include/trace/events/kvm.h: kvm_vcpu_wakeup(__u64 ns, bool waited, bool valid) */
static void probe_wakeup(void *data, __u64 ns, bool waited, bool valid)
{
	if (waited)
		VM_ADD(halts, 1);
	else
		VM_ADD(polls, 1);
	VM_ADD(halt_ns, ns);
}

/* Table of KVM tracepoints we attach to, located by name inside kvm.ko. */
static struct kvm_probe {
	const char *name;
	void *probe;
	struct tracepoint *tp;  /* non-NULL while attached */
} probes[] = {
	{ "kvm_entry", probe_entry },
	{ "kvm_exit", probe_exit },
	{ "kvm_pio", probe_pio },
	{ "kvm_mmio", probe_mmio },
	{ "kvm_userspace_exit", probe_uexit },
	{ "kvm_vcpu_wakeup", probe_wakeup },
};

static DEFINE_MUTEX(probe_mutex);    /* guards probes[].tp */
static struct module *kvm_mod;       /* kvm.ko while attached */

static void detach_all(void)
{
	bool any = false;
	size_t i;

	for (i = 0; i < ARRAY_SIZE(probes); i++) {
		if (!probes[i].tp)
			continue;
		tracepoint_probe_unregister(probes[i].tp, probes[i].probe, NULL);
		probes[i].tp = NULL;
		any = true;
	}
	if (any)
		tracepoint_synchronize_unregister();  /* no probe still running after this */
	kvm_mod = NULL;
}

/* Attach every known probe found in `mod`'s tracepoint section. */
static void attach_module(struct module *mod)
{
	unsigned int i;
	size_t j;

	for (i = 0; i < mod->num_tracepoints; i++) {
		struct tracepoint *tp = tracepoint_ptr_deref(&mod->tracepoints_ptrs[i]);

		for (j = 0; j < ARRAY_SIZE(probes); j++) {
			if (probes[j].tp || strcmp(tp->name, probes[j].name))
				continue;
			if (tracepoint_probe_register(tp, probes[j].probe, NULL) == 0)
				probes[j].tp = tp;
			else
				pr_warn("failed to attach %s\n", probes[j].name);
		}
	}
	kvm_mod = mod;
	pr_info("attached to %s tracepoints\n", mod->name);
}

/*
 * Called for every module that carries tracepoints, including those already
 * loaded when the notifier is registered. Only kvm.ko is of interest.
 */
static int tp_module_cb(struct notifier_block *nb, unsigned long val, void *data)
{
	struct tp_module *tp_mod = data;

	if (strcmp(tp_mod->mod->name, "kvm"))
		return NOTIFY_OK;

	mutex_lock(&probe_mutex);
	if (val == MODULE_STATE_COMING)
		attach_module(tp_mod->mod);
	else if (val == MODULE_STATE_GOING && kvm_mod == tp_mod->mod) {
		detach_all();
		pr_info("kvm unloaded, probes detached\n");
	}
	mutex_unlock(&probe_mutex);
	return NOTIFY_OK;
}

static struct notifier_block tp_module_nb = { .notifier_call = tp_module_cb };

/* ---- /proc interface ---- */

static struct proc_dir_entry *proc_dir;

/* Remove records whose QEMU process has exited (process context only). */
static void prune_dead(void)
{
	struct vm_stat *vs;
	struct hlist_node *tmp;
	unsigned long flags;
	int bkt;

	spin_lock_irqsave(&vm_lock, flags);
	hash_for_each_safe(vm_table, bkt, tmp, vs, node) {
		bool alive;

		rcu_read_lock();
		alive = pid_task(find_vpid(vs->tgid), PIDTYPE_TGID) != NULL;
		rcu_read_unlock();
		if (alive)
			continue;
		hash_del_rcu(&vs->node);
		vm_count--;
		kfree_rcu(vs, rcu);
	}
	spin_unlock_irqrestore(&vm_lock, flags);
}

/* /proc/nixpit_kvmstat/vms — one JSON object per VM. */
static int vms_show(struct seq_file *m, void *v)
{
	struct vm_stat *vs;
	int bkt;

	prune_dead();
	rcu_read_lock();
	hash_for_each_rcu(vm_table, bkt, vs, node) {
		seq_printf(m, "{\"pid\":%d,\"comm\":\"", vs->tgid);
		seq_escape(m, vs->comm, "\"\\");
		seq_printf(m,
			   "\",\"exits\":%lld,\"guest_ns\":%lld,\"pio\":%lld,\"mmio\":%lld,"
			   "\"userspace_exits\":%lld,\"halts\":%lld,\"halt_polls\":%lld,"
			   "\"halt_ns\":%lld}\n",
			   atomic64_read(&vs->exits), atomic64_read(&vs->guest_ns),
			   atomic64_read(&vs->pio), atomic64_read(&vs->mmio),
			   atomic64_read(&vs->uexits), atomic64_read(&vs->halts),
			   atomic64_read(&vs->polls), atomic64_read(&vs->halt_ns));
	}
	rcu_read_unlock();
	return 0;
}

/* /proc/nixpit_kvmstat/status — module health and which probes are attached. */
static int status_show(struct seq_file *m, void *v)
{
	size_t i;

	mutex_lock(&probe_mutex);
	seq_printf(m, "{\"module\":\"nixpit_kvmstat\",\"version\":\"%s\",\"kvm_loaded\":%s,"
		   "\"vms\":%u,\"dropped\":%lld,\"probes\":{",
		   KVMSTAT_VERSION, kvm_mod ? "true" : "false", READ_ONCE(vm_count),
		   atomic64_read(&dropped));
	for (i = 0; i < ARRAY_SIZE(probes); i++)
		seq_printf(m, "%s\"%s\":%s", i ? "," : "", probes[i].name,
			   probes[i].tp ? "true" : "false");
	seq_puts(m, "}}\n");
	mutex_unlock(&probe_mutex);
	return 0;
}

static int vms_open(struct inode *inode, struct file *file)
{
	return single_open(file, vms_show, NULL);
}

static int status_open(struct inode *inode, struct file *file)
{
	return single_open(file, status_show, NULL);
}

/* Drop every record (writers: root only, mode 0200). New records appear on the next exit. */
static void reset_all(void)
{
	struct vm_stat *vs;
	struct hlist_node *tmp;
	unsigned long flags;
	int bkt;

	spin_lock_irqsave(&vm_lock, flags);
	hash_for_each_safe(vm_table, bkt, tmp, vs, node) {
		hash_del_rcu(&vs->node);
		kfree_rcu(vs, rcu);
	}
	vm_count = 0;
	spin_unlock_irqrestore(&vm_lock, flags);
	atomic64_set(&dropped, 0);
}

/* /proc/nixpit_kvmstat/control — accepts "reset". */
static ssize_t control_write(struct file *file, const char __user *ubuf,
			     size_t count, loff_t *ppos)
{
	char buf[16];
	size_t len = min(count, sizeof(buf) - 1);

	if (copy_from_user(buf, ubuf, len))
		return -EFAULT;
	buf[len] = '\0';
	strim(buf);
	if (strcmp(buf, "reset"))
		return -EINVAL;
	reset_all();
	return count;
}

static const struct proc_ops vms_ops = {
	.proc_open = vms_open, .proc_read = seq_read,
	.proc_lseek = seq_lseek, .proc_release = single_release,
};
static const struct proc_ops status_ops = {
	.proc_open = status_open, .proc_read = seq_read,
	.proc_lseek = seq_lseek, .proc_release = single_release,
};
static const struct proc_ops control_ops = { .proc_write = control_write };

static int __init nixpit_kvmstat_init(void)
{
	int ret;

	proc_dir = proc_mkdir("nixpit_kvmstat", NULL);
	if (!proc_dir)
		return -ENOMEM;
	if (!proc_create("vms", 0444, proc_dir, &vms_ops) ||
	    !proc_create("status", 0444, proc_dir, &status_ops) ||
	    !proc_create("control", 0200, proc_dir, &control_ops)) {
		proc_remove(proc_dir);
		return -ENOMEM;
	}

	/* Also invokes the callback for kvm.ko if it is already loaded. */
	ret = register_tracepoint_module_notifier(&tp_module_nb);
	if (ret) {
		proc_remove(proc_dir);
		return ret;
	}
	pr_info("loaded v%s (kvm %s)\n", KVMSTAT_VERSION, kvm_mod ? "attached" : "not loaded yet");
	return 0;
}

static void __exit nixpit_kvmstat_exit(void)
{
	unregister_tracepoint_module_notifier(&tp_module_nb);
	mutex_lock(&probe_mutex);
	detach_all();
	mutex_unlock(&probe_mutex);
	proc_remove(proc_dir);
	reset_all();
	rcu_barrier();  /* wait for kfree_rcu callbacks before the module text goes away */
	pr_info("unloaded\n");
}

module_init(nixpit_kvmstat_init);
module_exit(nixpit_kvmstat_exit);
