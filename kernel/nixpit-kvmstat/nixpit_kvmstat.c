// SPDX-License-Identifier: GPL-2.0
/*
 * nixpit_kvmstat: logs what each virtual machine keeps doing.
 *
 * init:        starts one thread
 * the thread:  every 5 seconds, adds up the events of each VM and logs them
 * exit:        stops the thread
 *
 * KVM already counts these events for every virtual CPU. We only read them.
 */
#include <linux/init.h>
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/kthread.h>
#include <linux/delay.h>
#include <linux/sched/signal.h>
#include <linux/fdtable.h>
#include <linux/fs.h>
#include <linux/magic.h>
#include <linux/kvm_host.h>

/* One kind of event, and how many times it happened. */
struct event {
	const char *name;
	u64 count;
};

static struct task_struct *thread;

/* Each virtual CPU is an open file named "kvm-vcpu:0", "kvm-vcpu:1"... */
static int is_vcpu(struct file *f)
{
	/* the first check keeps out a normal file that uses that name */
	return file_inode(f)->i_sb->s_magic == ANON_INODE_FS_MAGIC &&
	       strncmp(f->f_path.dentry->d_name.name, "kvm-vcpu:", 9) == 0;
}

/* Add up the events of one program. Returns how many virtual CPUs it has. */
static int count_vm(struct task_struct *p, struct event *events)
{
	struct kvm_vcpu *vcpu;
	struct file *f;
	unsigned int fd;
	int vcpus = 0;

	task_lock(p);		/* so its list of open files stays */
	if (p->files) {
		spin_lock(&p->files->file_lock);	/* so no file closes */
		for (fd = 0; fd < files_fdtable(p->files)->max_fds; fd++) {
			f = files_lookup_fd_locked(p->files, fd);
			if (f && is_vcpu(f)) {
				vcpu = f->private_data;
				events[0].count += vcpu->stat.exits;
				events[1].count += vcpu->stat.io_exits;
				events[2].count += vcpu->stat.mmio_exits;
				events[3].count += vcpu->stat.halt_exits;
				vcpus++;
			}
		}
		spin_unlock(&p->files->file_lock);
	}
	task_unlock(p);
	return vcpus;
}

/* Go through every program. The ones with virtual CPUs are VMs. */
static void log_all_vms(void)
{
	struct task_struct *p;
	int i;

	rcu_read_lock();	/* so the list of programs stays */
	for_each_process(p) {
		struct event events[4] = {
			{ "pauses" }, { "ports" }, { "devmem" }, { "halts" },
		};

		if (count_vm(p, events) == 0)
			continue;	/* not a VM */

		for (i = 0; i < 4; i++)
			pr_info("nixpit_kvmstat: pid=%d %s=%llu\n",
				p->pid, events[i].name, events[i].count);
	}
	rcu_read_unlock();
}

/* The thread: log, sleep, repeat until the module is removed. */
static int log_loop(void *unused)
{
	while (!kthread_should_stop()) {
		log_all_vms();
		ssleep(5);	/* sleep for 5 seconds */
	}
	return 0;
}

static int __init nixpit_kvmstat_init(void)
{
	thread = kthread_run(log_loop, NULL, "nixpit_kvmstat");
	if (IS_ERR(thread))
		return PTR_ERR(thread);
	pr_info("nixpit_kvmstat: loaded\n");
	return 0;
}

static void __exit nixpit_kvmstat_exit(void)
{
	kthread_stop(thread);
	pr_info("nixpit_kvmstat: unloaded\n");
}

module_init(nixpit_kvmstat_init);
module_exit(nixpit_kvmstat_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("NixPit");
MODULE_DESCRIPTION("Events of each KVM virtual machine");
MODULE_VERSION("4.0.0");
