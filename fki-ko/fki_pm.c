// SPDX-License-Identifier: GPL-2.0-only
/*
 * The foreign kernel through a system suspend. Linux freezes its processes and suspends its devices, and neither step
 * knows of a CPU inside the foreign kernel: it holds its Linux CPU with interrupts masked, its first one is a user task
 * the freezer waits for in vain, and it goes on asking for files and services that are asleep. So before any of that
 * (PM_SUSPEND_PREPARE) the foreign kernel is stopped as a whole, and it goes on after everything is back
 * (PM_POST_SUSPEND).
 *
 * The gate is where every way into the foreign kernel passes: fki_enter(), and the return of each call of fki's that let
 * Linux run. While it closes, each foreign CPU is made to come to it (fki_kick_cpu) and waits there. It is shut when all
 * of them wait at once. Until then none waits for good: one that waits may hold what another inside the foreign kernel
 * spins for, so after FKI_GATE_ROUND it goes in again and comes back at its next call. When they do not come together in
 * FKI_GATE_LIMIT, the suspend is refused, and all goes on as before.
 *
 * A CPU in a host call that a service has not answered (fki_hostcall.c) counts as waiting: it is in Linux, asleep where
 * the freezer can take it, and passes the gate when it is answered. The service may be frozen already, before the
 * kernel is asked to suspend at all (systemd freezes the user's sessions first).
 */
#include "fki.h"
#include "fki_internal.h"
#include <linux/delay.h>
#include <linux/freezer.h>
#include <linux/irqflags.h>
#include <linux/jiffies.h>
#include <linux/ktime.h>
#include <linux/kthread.h>
#include <linux/module.h>
#include <linux/notifier.h>
#include <linux/percpu.h>
#include <linux/preempt.h>
#include <linux/sched.h>
#include <linux/smp.h>
#include <linux/spinlock.h>
#include <linux/suspend.h>
#include <linux/wait.h>

#define FKI_GATE_ROUND (HZ / 50 + 1)	/* 20 ms and more: a kicked CPU comes to the gate well within it */
#define FKI_GATE_LIMIT_MS 3000

enum { GATE_OPEN, GATE_CLOSING, GATE_SHUT, GATE_OPENING };	/* OPENING: the foreign kernel is told of its sleep first */
enum { AT_NONE, AT_FOREIGN, AT_LINUX, AT_QUIET };	/* where a CPU's foreign kernel is; AT_QUIET: it can stay there */

static int fki_gate;
static DEFINE_SPINLOCK(fki_gate_lock);	/* fki_gate's changes, and a CPU's leave to go in while it is not open */
static DECLARE_WAIT_QUEUE_HEAD(fki_gate_wait);
static DEFINE_PER_CPU(int, fki_at);
static void (*fki_slept_fn)(fki_u64 from, fki_u64 to);
static fki_u64 fki_slept_from;		/* fki_slept: the counter when the gate was shut, not told yet */
static bool fki_slept;

/* Asleep until the gate leaves the state it was seen in, or for t jiffies; the freezer may take the task as it sleeps. */
static void fki_gate_sleep(int seen, long t)
{
	DEFINE_WAIT(wait);

	prepare_to_wait(&fki_gate_wait, &wait, TASK_IDLE | TASK_FREEZABLE);
	if (READ_ONCE(fki_gate) == seen)
		schedule_timeout(t);
	finish_wait(&fki_gate_wait, &wait);
}

/* The gate is not open: interrupts and preemption off, as on return. */
static noinline void fki_gate_slow(void)
{
	bool waited = false;
	int gate;

	for (;;) {
		local_irq_enable();
		fki_fpsimd_forget();	/* the last thing before the foreign kernel (or its fki_slept_fn): Linux ran here */
		local_irq_disable();
		spin_lock(&fki_gate_lock);
		gate = fki_gate;
		if (gate == GATE_OPEN || gate == GATE_OPENING || (gate == GATE_CLOSING && waited)) {
			if (fki_slept) {	/* before any foreign CPU goes in: the others wait, or wait for this lock */
				fki_slept = false;
				if (fki_slept_fn)
					fki_slept_fn(fki_slept_from, fki_counter());
			}
			if (gate == GATE_OPENING)
				WRITE_ONCE(fki_gate, GATE_OPEN);
			__this_cpu_write(fki_at, AT_FOREIGN);
			spin_unlock(&fki_gate_lock);
			return;
		}
		__this_cpu_write(fki_at, AT_QUIET);
		spin_unlock(&fki_gate_lock);
		local_irq_enable();
		preempt_enable();
		fki_gate_sleep(gate, gate == GATE_CLOSING ? FKI_GATE_ROUND : MAX_SCHEDULE_TIMEOUT);
		waited = gate == GATE_CLOSING;
		preempt_disable();
		local_irq_disable();
	}
}

/* This CPU goes into the foreign kernel (interrupts and preemption off, and what Linux left in the FP registers forgotten) */
void fki_gate_in(void)
{
	__this_cpu_write(fki_at, AT_FOREIGN);
	smp_mb();	/* pairs with fki_gate_close: it sees this CPU in, or this CPU sees the gate */
	if (unlikely(READ_ONCE(fki_gate) != GATE_OPEN))
		fki_gate_slow();
}

/* It is Linux that runs here now, inside a call of the foreign kernel's (fki_gate_in ends it) */
void fki_gate_out(void)
{
	__this_cpu_write(fki_at, AT_LINUX);
}

/* The foreign kernel has left this CPU */
void fki_gate_left(void)
{
	__this_cpu_write(fki_at, AT_NONE);
}

/* This CPU's task, inside a call, waits for a process that may be frozen (TASK_FREEZABLE): no reason not to suspend */
void fki_gate_quiet(bool quiet)
{
	this_cpu_write(fki_at, quiet ? AT_QUIET : AT_LINUX);
}

/* A helper thread's pause (fki_msleep): over the suspend too; true when it was asleep for one */
bool fki_gate_pause(void)
{
	bool shut = false;

	while (READ_ONCE(fki_gate) == GATE_SHUT && !((current->flags & PF_KTHREAD) && kthread_should_stop())) {
		shut = true;
		fki_gate_sleep(GATE_SHUT, MAX_SCHEDULE_TIMEOUT);
	}
	return shut;
}

int fki_suspend_register(void (*slept)(fki_u64 from, fki_u64 to))
{
	int err = 0;

	spin_lock_irq(&fki_gate_lock);
	if (fki_slept_fn)
		err = -EBUSY;
	else
		fki_slept_fn = slept;
	spin_unlock_irq(&fki_gate_lock);
	return err;
}
EXPORT_SYMBOL(fki_suspend_register);

void fki_suspend_unregister(void)
{
	spin_lock_irq(&fki_gate_lock);
	fki_slept_fn = NULL;
	fki_slept = false;
	spin_unlock_irq(&fki_gate_lock);
}
EXPORT_SYMBOL(fki_suspend_unregister);

#ifdef CONFIG_PM_SLEEP
/* Under fki_gate_lock: a CPU that is not at the gate (nr_cpu_ids: none), and whether there is a foreign kernel at all */
static int fki_gate_missing(bool *foreign)
{
	int cpu, at, missing = nr_cpu_ids;

	*foreign = false;
	for_each_possible_cpu(cpu) {
		at = READ_ONCE(*per_cpu_ptr(&fki_at, cpu));
		if (at != AT_NONE)
			*foreign = true;
		if (at == AT_FOREIGN || at == AT_LINUX)
			missing = cpu;
	}
	return missing;
}

static void fki_gate_open(void)
{
	bool foreign;

	spin_lock_irq(&fki_gate_lock);
	fki_gate_missing(&foreign);
	if (!foreign)
		fki_slept = false;	/* nobody was here to sleep: one that starts later is not told */
	WRITE_ONCE(fki_gate, fki_slept ? GATE_OPENING : GATE_OPEN);
	spin_unlock_irq(&fki_gate_lock);
	wake_up_all(&fki_gate_wait);
}

static int fki_gate_close(void)
{
	ktime_t end = ktime_add_ms(ktime_get(), FKI_GATE_LIMIT_MS);
	int cpu, missing;
	bool foreign;

	spin_lock_irq(&fki_gate_lock);
	WRITE_ONCE(fki_gate, GATE_CLOSING);
	spin_unlock_irq(&fki_gate_lock);
	smp_mb();	/* pairs with fki_gate_in */
	for (;;) {
		spin_lock_irq(&fki_gate_lock);
		missing = fki_gate_missing(&foreign);
		if (missing == nr_cpu_ids || (foreign && !fki_slept_fn))
			break;
		spin_unlock_irq(&fki_gate_lock);
		if (ktime_after(ktime_get(), end)) {
			pr_err("fki: the foreign kernel on CPU %d did not stop in %d ms: no suspend\n", missing, FKI_GATE_LIMIT_MS);
			goto refuse;
		}
		for_each_online_cpu(cpu) {
			int at = READ_ONCE(*per_cpu_ptr(&fki_at, cpu));

			if (at == AT_FOREIGN || at == AT_LINUX)
				fki_kick_linux_cpu(cpu);
		}
		usleep_range(1000, 2000);
	}
	if (foreign && !fki_slept_fn) {
		spin_unlock_irq(&fki_gate_lock);
		pr_err("fki: the foreign kernel that runs cannot be suspended (it has not asked to be told): no suspend\n");
		goto refuse;
	}
	if (foreign && !fki_slept) {	/* (still true: it has slept, and no CPU of its has gone in since) */
		fki_slept = true;
		fki_slept_from = fki_counter();
	}
	WRITE_ONCE(fki_gate, GATE_SHUT);
	spin_unlock_irq(&fki_gate_lock);
	wake_up_all(&fki_gate_wait);	/* those in a round sleep on, without its end */
	if (foreign)
		pr_info("fki: the foreign kernel is stopped for the suspend\n");
	return 0;
refuse:
	fki_gate_open();
	return -EBUSY;
}

static int fki_pm_event(struct notifier_block *nb, unsigned long event, void *unused)
{
	bool foreign;

	switch (event) {
	case PM_SUSPEND_PREPARE:
		return notifier_from_errno(fki_gate_close());
	case PM_POST_SUSPEND:
		fki_gate_open();
		return NOTIFY_OK;
	case PM_HIBERNATION_PREPARE:
	case PM_RESTORE_PREPARE:
		/* the image is made and read with the CPUs' own state lost, and takes minutes of I/O: never tried */
		spin_lock_irq(&fki_gate_lock);
		fki_gate_missing(&foreign);
		spin_unlock_irq(&fki_gate_lock);
		if (!foreign)
			return NOTIFY_OK;
		pr_err("fki: no hibernation while a foreign kernel runs\n");
		return notifier_from_errno(-EBUSY);
	}
	return NOTIFY_DONE;
}

static struct notifier_block fki_pm_nb = { .notifier_call = fki_pm_event };

int fki_pm_init(void)
{
	return register_pm_notifier(&fki_pm_nb);
}

void fki_pm_exit(void)
{
	unregister_pm_notifier(&fki_pm_nb);
}
#else
int fki_pm_init(void) { return 0; }
void fki_pm_exit(void) { }
#endif
