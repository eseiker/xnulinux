// SPDX-License-Identifier: GPL-2.0-only
/*
 * Linux's CPUs back from a foreign kernel that does not return them (fki_guard_start, fki.h).
 *
 * The foreign kernel runs with every interrupt masked, and there is no interrupt on this hardware that is not: a CPU
 * that spins there is lost to Linux, and soon all of Linux waits for it (an IPI that needs an answer, RCU). So its CPUs
 * are watched: each way into the foreign kernel passes fki_gate_in() (fki_pm.c), which counts, and a CPU that is still
 * inside with the same count for the whole of the limit does not answer. What takes it out is not an interrupt either:
 * the foreign module's cut() changes the instructions that CPU fetches.
 *
 * Whoever still runs does the watching: a thread on a CPU the foreign kernel does not have, where there is one, and each
 * foreign CPU as it goes in, since that thread's CPU may be the one that is lost.
 */
#include "fki.h"
#include "fki_internal.h"
#include "fki_at.h"
#include <linux/cpumask.h>
#include <linux/hrtimer.h>
#include <linux/kprobes.h>
#include <linux/kthread.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/percpu.h>
#include <linux/printk.h>
#include <linux/sched.h>
#include <linux/spinlock.h>

/*
 * The limit is that many looks at a CPU with nothing changed, and not a time: where all of Linux stood still (a virtual
 * machine that was paused), the counter has gone on, but only one look has been missed.
 */
#define GUARD_LOOKS 10

static const struct fki_guard_ops *guard_ops;
static unsigned int guard_ms;		/* the limit; 0: not watching */
static fki_u64 guard_step, guard_last;	/* the counter's ticks between two looks, and at the last one */
static bool guard_cut, guard_late;
static void *guard_thread;
static DEFINE_RAW_SPINLOCK(guard_lock);
struct guard_seen { unsigned long in; unsigned int same; };
static DEFINE_PER_CPU(struct guard_seen, guard_seen);

static void guard_look(void)	/* under guard_lock, interrupts off */
{
	unsigned int ms = READ_ONCE(guard_ms);
	int cpu, lost = -1;

	for_each_online_cpu(cpu) {
		struct guard_seen *s = per_cpu_ptr(&guard_seen, cpu);
		unsigned long in = READ_ONCE(*per_cpu_ptr(&fki_in, cpu));

		if (READ_ONCE(*per_cpu_ptr(&fki_at, cpu)) != AT_FOREIGN || in != s->in) {
			s->in = in;
			s->same = 0;
			continue;
		}
		s->same++;
		if (s->same >= GUARD_LOOKS / 2)
			fki_kick_linux_cpu(cpu);	/* foreign user code runs with interrupts on: that one answers */
		if (s->same >= GUARD_LOOKS) {
			s->same = 0;
			lost = cpu;
		}
	}
	if (lost < 0)
		return;
	if (guard_cut) {
		if (!guard_late)
			pr_alert("fki: CPU %d is still in the foreign kernel, %u ms after it was cut off\n", lost, ms);
		guard_late = true;
		return;
	}
	guard_cut = true;
	guard_ops->cut();	/* before a word is printed: the console may be waiting for that CPU */
	pr_alert("fki: CPU %d was in the foreign kernel for %u ms without a call, interrupts masked: the foreign kernel is cut off\n",
		 lost, ms);
}

/* Any context; interrupts and preemption may be off */
void fki_guard_poll(void)
{
	unsigned long flags;
	fki_u64 now;

	if (!READ_ONCE(guard_ms))
		return;
	now = fki_counter();
	if (now - READ_ONCE(guard_last) < READ_ONCE(guard_step) || !raw_spin_trylock_irqsave(&guard_lock, flags))
		return;
	if (guard_ops && now - guard_last >= READ_ONCE(guard_step)) {
		WRITE_ONCE(guard_last, now);
		guard_look();
	}
	raw_spin_unlock_irqrestore(&guard_lock, flags);
}

/*
 * On hrtimers, since jiffies may stand still, the CPU that counts them being the one that is lost; and pinned ones: Linux
 * puts the timers of an idle CPU on a busy one, which that CPU is.
 */
static int guard_fn(void *unused)
{
	while (!kthread_should_stop()) {
		ktime_t t = ms_to_ktime(max(READ_ONCE(guard_ms) / GUARD_LOOKS, 1U));

		if (!READ_ONCE(guard_ms))
			t = ms_to_ktime(100);
		set_current_state(TASK_IDLE);
		if (!kthread_should_stop())
			schedule_hrtimeout_range(&t, NSEC_PER_MSEC, HRTIMER_MODE_REL_PINNED);
		__set_current_state(TASK_RUNNING);
		fki_guard_poll();
	}
	return 0;
}

static void guard_set(unsigned int ms)	/* without the lock: cut() may end up here */
{
	WRITE_ONCE(guard_step, div_u64(fki_counter_frequency() * ms, 1000 * GUARD_LOOKS));
	WRITE_ONCE(guard_ms, ms);
}

int fki_guard_start(int cpu, unsigned int ms, const struct fki_guard_ops *ops)
{
	unsigned long flags;
	int c, err = 0;

	raw_spin_lock_irqsave(&guard_lock, flags);
	if (guard_ops) {
		err = -EBUSY;
	} else {
		WRITE_ONCE(guard_ops, ops);
		guard_cut = guard_late = false;
		for_each_possible_cpu(c)
			per_cpu_ptr(&guard_seen, c)->same = 0;
		guard_last = fki_counter();
		guard_set(ms);
	}
	raw_spin_unlock_irqrestore(&guard_lock, flags);
	if (err)
		return err;
	guard_thread = fki_thread_start(guard_fn, NULL, cpu, "fki-guard");
	if (!guard_thread) {
		fki_guard_stop();
		return -ENOMEM;
	}
	return 0;
}
EXPORT_SYMBOL(fki_guard_start);

void fki_guard_limit(unsigned int ms)
{
	if (READ_ONCE(guard_ops) && ms != READ_ONCE(guard_ms))
		guard_set(ms);
}
EXPORT_SYMBOL(fki_guard_limit);

void fki_guard_stop(void)
{
	unsigned long flags;

	fki_thread_stop(guard_thread);
	guard_thread = NULL;
	raw_spin_lock_irqsave(&guard_lock, flags);
	WRITE_ONCE(guard_ms, 0);
	WRITE_ONCE(guard_ops, NULL);
	raw_spin_unlock_irqrestore(&guard_lock, flags);
}
EXPORT_SYMBOL(fki_guard_stop);

/*
 * An exception of the foreign kernel's on this CPU that Linux could only panic over (fki_arm64.c): where the CPU goes on
 * instead, out of the foreign kernel, or 0: it is not the foreign kernel's own code that took it, or nobody guards it.
 */
unsigned long fki_guard_out(void)
{
	const struct fki_guard_ops *ops = READ_ONCE(guard_ops);

	return ops && fki_foreign_here() ? ops->out() : 0;
}
NOKPROBE_SYMBOL(fki_guard_out);
