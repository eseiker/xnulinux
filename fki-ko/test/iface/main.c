// SPDX-License-Identifier: GPL-2.0-only
/*
 * What fki exports and xnu.ko relies on, called on a real kernel the way xnu.ko calls it and held against what fki.h
 * says of each call, and against the kernel's own answer where it has one. One group of calls per load (t=); every
 * check is one line in the kernel log, "ok" or "FAIL". run.sh loads fki.ko with the parameters a group needs, makes
 * the file, the firmware blob and the frames a group uses, and reads the verdict. Loading the module is the test; it
 * never stays loaded.
 */
#include <linux/completion.h>
#include <linux/delay.h>
#include <linux/etherdevice.h>
#include <linux/fs.h>
#include <linux/hardirq.h>
#include <linux/iopoll.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/skbuff.h>
#include <linux/string.h>
#include <linux/suspend.h>
#include <linux/vmalloc.h>
#include <asm/cacheflush.h>
#include <asm/cpufeature.h>
#include <asm/cputype.h>
#include <asm/esr.h>
#include <asm/ptrace.h>
#include <asm/sysreg.h>
#include <asm/virt.h>
#include "fki.h"

static char *t = "", *path = "", *dev = "", *blob = "";
static unsigned long n, devn, pending, send, rounds = 20000;
static long want;
static int cpus[NR_CPUS], cpus_n;	/* fki's cpu_list, when it was loaded with one */
module_param(t, charp, 0);
module_param(path, charp, 0);
module_param(dev, charp, 0);
module_param(blob, charp, 0);
module_param(n, ulong, 0);
module_param(devn, ulong, 0);
module_param(pending, ulong, 0);
module_param(send, ulong, 0);
module_param(rounds, ulong, 0);
module_param(want, long, 0);
static int reg = 1, hc;			/* suspend: 0, no fki_suspend_register(); 1, the first CPU makes host calls */
static unsigned int secs = 60, hold;	/* suspend: how long at most; 1, the last CPU stays inside for it, until go is 0 */
static int go = 1;			/* suspend: 2 once the foreign kernel runs (holds); 0 written to it ends the run */
module_param(reg, int, 0);
module_param(hc, int, 0);
module_param(secs, uint, 0);
module_param(hold, uint, 0);
module_param(go, int, 0644);
static int noguard;			/* guard: n, only the n-th wrong and without the guard: what Linux does by itself */
module_param(noguard, int, 0);
module_param_array(cpus, int, &cpus_n, 0);

static int bad;
#define CHECK(cond, fmt, ...) do {						\
	int ok_ = !!(cond);							\
	pr_info("ifacetest: %s: " fmt "\n", ok_ ? "ok" : "FAIL", ##__VA_ARGS__);	\
	bad |= !ok_;								\
} while (0)

long ifacetest_on_stack(long (*fn)(void *), void *arg, void *top);
void ifacetest_simd(unsigned char b);
unsigned long ifacetest_peek(unsigned long addr);
unsigned long ifacetest_undef(void);
extern char ifacetest_peek_insn[], ifacetest_undef_insn[];

/*
 * fn(arg) as host code inside a foreign context, the way xnu.ko runs what XNU asks of it: fki_enter() (no preemption, no
 * interrupts, the foreign keys), then Linux's own keys again for the host code (xnu_world_upcall in xnu-ko/world.S), on
 * a stack that is not the task's, as XNU's are not: where fki lets Linux run it has to find it a stack of Linux's.
 */
#define NO_PAC __attribute__((target("branch-protection=none")))
static const struct fki_pac_keys foreign = { { 0x11, 0x12 }, { 0x21, 0x22 }, { 0x31, 0x32 }, { 0x41, 0x42 }, { 0x51, 0x52 }, ~0ULL };
static void *stack_mem, *stack_top;

static NO_PAC long in_foreign_on(void *top, long (*fn)(void *), void *arg, struct fki_pac_keys *seen)
{
	struct fki_pac_keys saved, mine, tmp;
	unsigned long cookie;
	long r;

	cookie = fki_enter(&foreign, &saved);
	fki_pac_swap(&saved, &mine);
	r = ifacetest_on_stack(fn, arg, top);
	fki_pac_swap(&mine, &tmp);
	fki_leave(cookie, &saved);
	if (seen)
		*seen = mine;
	return r;
}

static long in_foreign(long (*fn)(void *), void *arg, struct fki_pac_keys *seen)
{
	return in_foreign_on(stack_top, fn, arg, seen);
}

static int map(int c)	/* the Linux CPU of the foreign kernel's CPU c */
{
	if (!cpus_n)
		return c;
	return c >= 0 && c < cpus_n ? cpus[c] : -1;
}

static int is_cpu(int c)
{
	return c >= 0 && c < nr_cpu_ids && cpu_online(c);
}

/* ---- entering and leaving ---- */

struct inside { int irqs_off, preempt, cpu, fki_cpu, own_stack; };

/*
 * Without CONFIG_PREEMPT_COUNT (e.g. voluntary-preempt cloud builds),
 * preempt_disable() is barrier() and does not increment the thread's
 * preempt count: interrupts off is all that shows inside fki_enter().
 */
static int in_atomic_foreign(void)
{
	return irqs_disabled() && (!IS_ENABLED(CONFIG_PREEMPT_COUNT) || preempt_count());
}

static long inside_fn(void *p)
{
	struct inside *s = p;

	s->own_stack = (void *)&s >= stack_top - THREAD_SIZE && (void *)&s < stack_top;
	s->irqs_off = irqs_disabled();
	s->preempt = preempt_count();
	s->cpu = smp_processor_id();
	s->fki_cpu = fki_cpu_id();
	return 0;
}

static void t_enter(void)
{
	unsigned long caps = fki_caps();
	int pac = system_supports_address_auth(), pre = preempt_count();
	struct fki_pac_keys seen = {};
	struct inside s = {};
	u64 k0[2] = {}, k1[2] = {};

	CHECK(fki_version() == FKI_VERSION, "fki_version() = %d, fki.h is version %d", fki_version(), FKI_VERSION);
	CHECK(fki_page_shift() == PAGE_SHIFT, "fki_page_shift() = %u: Linux's pages are %lu KiB", fki_page_shift(), PAGE_SIZE >> 10);
	CHECK(!(caps & (FKI_CAP_EL0 | FKI_CAP_HIGH_WINDOW)) && !!(caps & FKI_CAP_PAC) == pac,
	      "fki_caps() = %#lx: a native host (Linux at EL%d), per-context pointer authentication keys %s (this CPU has %s)",
	      caps, is_kernel_in_hyp_mode() ? 2 : 1, caps & FKI_CAP_PAC ? "offered" : "not offered", pac ? "them" : "none");
	if (pac) {
		k0[0] = read_sysreg_s(SYS_APIAKEYLO_EL1);
		k0[1] = read_sysreg_s(SYS_APIAKEYHI_EL1);
	}
	in_foreign(inside_fn, &s, &seen);
	if (pac) {
		k1[0] = read_sysreg_s(SYS_APIAKEYLO_EL1);
		k1[1] = read_sysreg_s(SYS_APIAKEYHI_EL1);
	}
	CHECK(s.irqs_off && (!IS_ENABLED(CONFIG_PREEMPT_COUNT) || s.preempt != pre) && s.own_stack,
	      "inside fki_enter(): interrupts %s, preempt count %#x (%#x outside), on %s stack",
	      s.irqs_off ? "off" : "ON", s.preempt, pre, s.own_stack ? "the test's own" : "the TASK's");
	CHECK(s.fki_cpu == s.cpu, "fki_cpu_id() = %d on Linux's CPU %d", s.fki_cpu, s.cpu);
	if (pac) {
		CHECK(!memcmp(&seen, &foreign, offsetof(struct fki_pac_keys, sctlr_en)) && seen.sctlr_en,
		      "the keys loaded inside are the foreign ones (APIA %#llx:%#llx, given %#llx:%#llx)",
		      seen.ia[1], seen.ia[0], foreign.ia[1], foreign.ia[0]);
		CHECK(k0[0] == k1[0] && k0[1] == k1[1], "after fki_leave(): Linux's own key again");
	}
	CHECK(!irqs_disabled() && preempt_count() == pre, "after fki_leave(): interrupts %s, preempt count %#x",
	      irqs_disabled() ? "OFF" : "on", preempt_count());
}

/* ---- the counter and the wall clock ---- */

static void t_clock(void)
{
	u64 f = fki_counter_frequency(), c0, c1, c, prev, sec, nsec;
	struct timespec64 ts;
	int i, back = 0;
	ktime_t k0, k1;
	s64 kns, cns;

	CHECK(f, "fki_counter_frequency() = %llu Hz", f);
	if (!f)
		return;
	preempt_disable(); c0 = fki_counter(); k0 = ktime_get(); preempt_enable();
	msleep(250);
	preempt_disable(); c1 = fki_counter(); k1 = ktime_get(); preempt_enable();
	kns = ktime_to_ns(ktime_sub(k1, k0));
	cns = div64_u64((c1 - c0) * NSEC_PER_SEC, f);
	CHECK(abs(cns - kns) * 100 < kns, "%lld ns by Linux's clock are %lld ns by fki_counter() at that frequency", kns, cns);
	for (i = 0, prev = fki_counter(); i < 100000; i++, prev = c) {
		c = fki_counter();
		if (c < prev)
			back++;
	}
	CHECK(!back, "100000 readings of fki_counter(): %d went backwards", back);
	fki_realtime(&sec, &nsec);
	ktime_get_real_ts64(&ts);
	CHECK(abs((s64)sec - ts.tv_sec) <= 1 && nsec < NSEC_PER_SEC, "fki_realtime() = %llu.%09llu, Linux's wall clock %lld.%09ld",
	      sec, nsec, (s64)ts.tv_sec, ts.tv_nsec);
}

/* ---- fki_idle_until() and fki_kick_cpu() ---- */

struct idle { u64 ns, max_ns; const volatile unsigned int *wake; int past; s64 us; int atomic; };

static long idle_fn(void *p)
{
	struct idle *i = p;
	u64 f = fki_counter_frequency();
	ktime_t t0 = ktime_get();

	fki_idle_until(i->past ? fki_counter() - 1 : fki_counter() + div64_u64(i->ns * f, NSEC_PER_SEC), i->max_ns, i->wake);
	i->us = ktime_us_delta(ktime_get(), t0);
	i->atomic = in_atomic_foreign();
	return 0;
}

static struct kick { unsigned long go; unsigned int wake, ms; int cpu, set_wake; } kick;

static int kick_fn(void *arg)
{
	fki_thread_wait(&kick.go);
	if (!READ_ONCE(kick.go))
		return 0;
	fki_msleep(kick.ms);
	if (kick.set_wake)
		WRITE_ONCE(kick.wake, 1);
	fki_kick_cpu(kick.cpu);
	return 0;
}

/* the idle call of the foreign kernel's CPU 0 (this task) with a kick from its CPU `from` after ms */
static s64 kicked(int from, unsigned int ms, int set_wake, const volatile unsigned int *wake)
{
	struct idle i = { .ns = 5 * NSEC_PER_SEC, .max_ns = 5 * NSEC_PER_SEC, .wake = wake };
	void *th;

	kick = (struct kick){ .ms = ms, .cpu = 0, .set_wake = set_wake };
	th = fki_thread_start(kick_fn, NULL, from, "ifacetest-kick");
	if (!th)
		return -1;
	WRITE_ONCE(kick.go, 1);
	fki_thread_wake(th);
	in_foreign(idle_fn, &i, NULL);
	fki_thread_stop(th);
	return i.us;
}

static struct hammer { unsigned long round; unsigned int wake; } hammer;

static int hammer_fn(void *arg)
{
	unsigned long seen = 0, r, i;

	while (!fki_thread_should_stop()) {
		r = READ_ONCE(hammer.round);
		if (r == seen) {
			cond_resched();
			continue;
		}
		seen = r;
		for (i = (r * 7919) % 300; i; i--)	/* the kick comes before, at and after the other CPU's going to sleep */
			cpu_relax();
		WRITE_ONCE(hammer.wake, 1);
		fki_kick_cpu(0);
	}
	return 0;
}

struct hammered { unsigned long late; s64 worst_us; };

static long hammer_idle_fn(void *p)
{
	struct hammered *h = p;
	u64 f = fki_counter_frequency();
	unsigned long r;

	for (r = 1; r <= rounds; r++) {
		ktime_t t0;
		s64 us;

		WRITE_ONCE(hammer.wake, 0);
		t0 = ktime_get();
		WRITE_ONCE(hammer.round, r);
		fki_idle_until(fki_counter() + f / 2, 500 * NSEC_PER_MSEC, &hammer.wake);
		us = ktime_us_delta(ktime_get(), t0);
		if (us > h->worst_us)
			h->worst_us = us;
		if (us > 250000)
			h->late++;
		while (!READ_ONCE(hammer.wake))		/* (a kick that woke the call before its word was set) */
			fki_yield();
	}
	return 0;
}

static void t_idle(void)
{
	struct idle i;
	struct hammered h = {};
	unsigned int one = 1;
	int ncpu = fki_num_cpus(), from = ncpu > 1 ? 1 : 0, err;
	void *th;
	s64 us;

	err = fki_bind_cpu(0);
	CHECK(!err && raw_smp_processor_id() == map(0), "fki_bind_cpu(0) = %d: this task is on Linux's CPU %d (the foreign kernel's CPU 0 is %d)",
	      err, raw_smp_processor_id(), map(0));
	if (err)
		return;
	i = (struct idle){ .ns = 50 * NSEC_PER_MSEC, .max_ns = NSEC_PER_SEC };
	in_foreign(idle_fn, &i, NULL);
	CHECK(i.us >= 49000 && i.us < 150000 && i.atomic, "fki_idle_until(a deadline in 50 ms, at most 1 s): back after %lld us, interrupts and preemption %s",
	      i.us, i.atomic ? "off again" : "NOT off again");
	i = (struct idle){ .ns = 5 * NSEC_PER_SEC, .max_ns = 30 * NSEC_PER_MSEC };
	in_foreign(idle_fn, &i, NULL);
	CHECK(i.us >= 29000 && i.us < 130000, "fki_idle_until(a deadline in 5 s, at most 30 ms): back after %lld us", i.us);
	i = (struct idle){ .past = 1, .max_ns = NSEC_PER_SEC };
	in_foreign(idle_fn, &i, NULL);
	CHECK(i.us < 20000 && i.atomic, "fki_idle_until(a deadline that has passed): back after %lld us", i.us);
	i = (struct idle){ .ns = 5 * NSEC_PER_SEC, .max_ns = 5 * NSEC_PER_SEC, .wake = &one };
	in_foreign(idle_fn, &i, NULL);
	CHECK(i.us < 20000, "fki_idle_until(a deadline in 5 s, a wake word already set): back after %lld us", i.us);

	us = kicked(from, 40, 1, &kick.wake);
	CHECK(us >= 0 && us < 1000000, "fki_idle_until(5 s) and, 40 ms later, fki_kick_cpu(0) with the wake word set, from the foreign CPU %d: back after %lld us", from, us);
	us = kicked(from, 40, 0, NULL);
	CHECK(us >= 0 && us < 1000000, "the same without a wake word: back after %lld us", us);

	th = fki_thread_start(hammer_fn, NULL, from, "ifacetest-kick");
	if (th) {
		in_foreign(hammer_idle_fn, &h, NULL);
		fki_thread_stop(th);
	}
	CHECK(th && !h.late, "%lu times fki_idle_until(500 ms) with the kick (word set first) arriving around the moment it goes to sleep: %lu slept on past the kick, the longest call %lld us",
	      rounds, h.late, h.worst_us);
}

/* ---- CPUs and helper threads ---- */

struct where { int cpu; u64 mpidr; unsigned long done; };

static int where_fn(void *arg)
{
	struct where *w = arg;

	w->cpu = smp_processor_id();
	w->mpidr = read_cpuid_mpidr();
	WRITE_ONCE(w->done, 1);
	return 0;
}

static int until(const unsigned long *flag, int ms)
{
	while (!READ_ONCE(*flag) && ms-- > 0)
		msleep(1);
	return READ_ONCE(*flag) != 0;
}

static struct waiter { unsigned long flag, woke, stopped; } waiter;

static int waiter_fn(void *arg)
{
	fki_thread_wait(&waiter.flag);
	WRITE_ONCE(waiter.woke, READ_ONCE(waiter.flag) ? 1 : 2);	/* 2: told to stop while it waited */
	while (!fki_thread_should_stop())
		fki_msleep(1);
	WRITE_ONCE(waiter.stopped, 1);
	return 0;
}

static void t_cpus(void)
{
	int ncpu = fki_num_cpus(), c, err;
	struct where w;
	fki_u64 m;
	void *th;

	CHECK(ncpu == (cpus_n ? cpus_n : num_online_cpus()), "fki_num_cpus() = %d (%s)", ncpu, cpus_n ? "the length of cpu_list" : "the CPUs online");
	for (c = -1; c <= ncpu; c++) {
		w = (struct where){ .cpu = -1 };
		m = ~0ULL;
		th = fki_thread_start(where_fn, &w, c, "ifacetest");
		err = fki_cpu_mpidr(c, &m);
		if (is_cpu(map(c))) {
			until(&w.done, 1000);
			CHECK(th && w.cpu == map(c) && !err && m == w.mpidr,
			      "the foreign kernel's CPU %d: fki_thread_start() ran its thread on Linux's CPU %d (to be %d); fki_cpu_mpidr() = %d, %#llx (that CPU reads %#llx)",
			      c, w.cpu, map(c), err, m, w.mpidr);
		} else {
			CHECK(!th && err == -EINVAL, "the foreign kernel's CPU %d, which is no CPU (Linux's %d): fki_thread_start() gave %s, fki_cpu_mpidr() = %d",
			      c, map(c), th ? "a thread" : "none", err);
			fki_kick_cpu(c);	/* nothing to kick, and nothing must happen */
		}
		fki_thread_stop(th);	/* (it has returned by itself: allowed) */
	}
	err = fki_bind_cpu(ncpu);
	CHECK(err == -EINVAL, "fki_bind_cpu(%d) = %d", ncpu, err);
	for (c = 0; c < ncpu && !is_cpu(map(c)); c++)
		;
	if (c == ncpu)
		return;
	err = fki_bind_cpu(c);
	CHECK(!err && raw_smp_processor_id() == map(c) && current->nr_cpus_allowed == 1, "fki_bind_cpu(%d) = %d: this task is on Linux's CPU %d and stays there", c, err, raw_smp_processor_id());

	waiter = (struct waiter){ };
	th = fki_thread_start(waiter_fn, NULL, c, "ifacetest");
	msleep(30);
	CHECK(th && !READ_ONCE(waiter.woke), "a thread in fki_thread_wait() with its flag clear: %s", READ_ONCE(waiter.woke) ? "did NOT wait" : "waits");
	WRITE_ONCE(waiter.flag, 1);
	fki_thread_wake(th);
	CHECK(until(&waiter.woke, 1000) && waiter.woke == 1, "the flag set and fki_thread_wake(): %s", waiter.woke ? "it goes on" : "it still WAITS");
	fki_thread_stop(th);
	CHECK(READ_ONCE(waiter.stopped), "fki_thread_stop(): the thread saw fki_thread_should_stop() and %s", waiter.stopped ? "returned" : "did NOT return");
	waiter = (struct waiter){ };
	th = fki_thread_start(waiter_fn, NULL, c, "ifacetest");
	msleep(30);
	fki_thread_stop(th);
	CHECK(waiter.woke == 2 && waiter.stopped, "fki_thread_stop() of a thread in fki_thread_wait(): %s", waiter.stopped ? "it returned" : "it did NOT return");
}

/* ---- the Ethernet link ---- */

#define TEST_PROTO 0x88b5	/* an ethertype for local experiments: the frames of this test (netpeer.c has the same) */
static const unsigned short lens[4] = { 60, 61, 590, 1514 };
static unsigned char *fbuf;

static void frame_fill(unsigned char *f, unsigned int proto, unsigned int seq, unsigned int len)
{
	unsigned int i;

	memset(f, 0xff, 6);
	memcpy(f + 6, "\x02xnut", 6);
	f[12] = proto >> 8; f[13] = proto;
	for (i = 14; i < len; i++)
		f[i] = i < 18 ? seq >> (8 * (17 - i)) : seq * 13 + i;
}

static int frame_ok(const unsigned char *f, long len, unsigned int seq)
{
	unsigned int i;

	if (len != lens[seq % 4])
		return 0;
	for (i = 14; i < len; i++)
		if (f[i] != (unsigned char)(i < 18 ? seq >> (8 * (17 - i)) : seq * 13 + i))
			return 0;
	return 1;
}

struct link { long pending0, good, wrong, other, errs, empty, pending1, sent, short_r, long_r, min_r, max_r; };

static long net_fn(void *p)
{
	struct link *s = p;
	unsigned int i;
	long r;

	s->pending0 = fki_net_pending();
	for (i = 0; i < 8192; i++) {
		r = fki_net_recv(fbuf, 2048);
		if (!r)
			break;
		if (r < 0)
			s->errs++;
		else if (r < 18 || fbuf[12] != TEST_PROTO >> 8 || fbuf[13] != (TEST_PROTO & 0xff))
			s->other++;
		else if (frame_ok(fbuf, r, s->good))	/* in the order they were sent */
			s->good++;
		else
			s->wrong++;
	}
	s->empty = fki_net_recv(fbuf, 2048);
	s->pending1 = fki_net_pending();
	for (i = 0; i < send; i++) {
		frame_fill(fbuf, TEST_PROTO, i, lens[i % 4]);
		if (fki_net_send(fbuf, lens[i % 4]) == lens[i % 4])
			s->sent++;
	}
	frame_fill(fbuf, TEST_PROTO + 1, 0, 1519);
	s->short_r = fki_net_send(fbuf, 13);
	s->long_r = fki_net_send(fbuf, 1519);
	s->min_r = fki_net_send(fbuf, 14);
	s->max_r = fki_net_send(fbuf, 1518);
	return 0;
}

static void t_net(void)
{
	struct link s = {};

	in_foreign(net_fn, &s, NULL);
	CHECK(s.good == pending && !s.wrong && !s.errs, "fki_net_recv(): %ld of the %lu frames Linux sent on xnu0, in order and whole; %ld damaged, %ld errors (and %ld frames of other kinds)",
	      s.good, pending, s.wrong, s.errs, s.other);
	CHECK(s.pending0 == s.good + s.wrong + s.errs + s.other, "fki_net_pending() before them = %ld", s.pending0);
	CHECK(!s.empty && !s.pending1, "with none left: fki_net_recv() = %ld, fki_net_pending() = %ld", s.empty, s.pending1);
	CHECK(s.sent == send, "fki_net_send() took %ld of %lu frames (60 to 1514 bytes)", s.sent, send);
	CHECK(s.short_r < 0 && s.long_r < 0 && s.min_r == 14 && s.max_r == 1518,
	      "fki_net_send() of 13, 14, 1518 and 1519 bytes = %ld, %ld, %ld, %ld", s.short_r, s.min_r, s.max_r, s.long_r);
}

static struct net_device *xnu0;
static int xmit_err;

static int xmit_fn(void *arg)
{
	struct sk_buff *skb;

	fki_msleep(100);
	skb = alloc_skb(LL_RESERVED_SPACE(xnu0) + 60, GFP_KERNEL);
	if (!skb) {
		xmit_err = -ENOMEM;
		return 0;
	}
	skb_reserve(skb, LL_RESERVED_SPACE(xnu0));
	skb_reset_mac_header(skb);
	frame_fill(skb_put(skb, 60), TEST_PROTO, 0, 60);
	skb_set_network_header(skb, ETH_HLEN);
	skb->dev = xnu0;
	skb->protocol = htons(TEST_PROTO);
	xmit_err = dev_queue_xmit(skb);
	return 0;
}

/* Linux sends a frame while the foreign kernel's first CPU idles: the idle call ends for it (fki_net_xmit) */
static void t_netwake(void)
{
	struct idle i = { .ns = 2 * NSEC_PER_SEC, .max_ns = 2 * NSEC_PER_SEC };
	struct link s = {};
	int ncpu = fki_num_cpus(), err;
	void *th;

	xnu0 = dev_get_by_name(&init_net, "xnu0");
	if (!xnu0 || !netif_running(xnu0)) {
		CHECK(0, "xnu0 is %s", xnu0 ? "not up" : "not there");
		goto out;
	}
	err = fki_bind_cpu(0);
	if (err) {
		CHECK(0, "fki_bind_cpu(0) = %d", err);
		goto out;
	}
	th = fki_thread_start(xmit_fn, NULL, ncpu - 1, "ifacetest-xmit");
	in_foreign(idle_fn, &i, NULL);
	fki_thread_stop(th);
	send = 0;
	in_foreign(net_fn, &s, NULL);
	CHECK(th && !xmit_err && i.us < 1000000 && s.good == 1,
	      "the foreign kernel's CPU 0 (Linux's %d) in fki_idle_until(2 s), Linux sends a frame on xnu0 100 ms later: the call is back after %lld us; the frame %s",
	      raw_smp_processor_id(), i.us, s.good == 1 ? "waits" : "is NOT there");
out:
	if (xnu0)
		dev_put(xnu0);
}

/* ---- byte channels and host events ---- */

/*
 * Channel 1 with a Linux process on its device (chanpeer.c, which run.sh started: it sleeps in read(), writes back
 * what it reads, 300 ms later writes "late", then reads until the end of the stream). The foreign kernel's calls are
 * made as xnu.ko makes them: inside fki_enter(), where the write has to wake the sleeping reader from; and what the
 * process does comes as the channel's host event, which ends the idle call of the foreign kernel's CPU 0.
 */
static const char chan_msg[] = "from the foreign kernel, inside fki_enter()";
struct chan_run {
	int open, busy, nochan, atomic, same, late_same;
	unsigned int state0, state1, ev1, ev2;
	unsigned long out0;
	long wrote, got, late, closed;
	s64 echo_us, late_us;
};

/* idle until one of the channel's events is pending, 3 s at most: the events taken, and how long it took */
static unsigned int chan_wait(s64 *us)
{
	ktime_t t0 = ktime_get();
	unsigned int ev = 0;

	do {
		fki_idle_until(fki_counter() + 3 * fki_counter_frequency(), 3ULL * NSEC_PER_SEC, NULL);
		ev |= fki_events();
	} while (!(ev & FKI_EVENT_CHAN(1)) && ktime_us_delta(ktime_get(), t0) < 3000000);
	*us = ktime_us_delta(ktime_get(), t0);
	return ev;
}

static long chan_fn(void *p)
{
	struct chan_run *c = p;
	unsigned long in, out;
	char b[64];

	c->open = fki_chan_open(1);
	c->busy = fki_chan_open(1);
	c->nochan = fki_chan_open(FKI_CHANNELS);
	if (c->open)
		return 0;
	fki_events();	/* (what was pending before: not this run's) */
	c->state0 = fki_chan_state(1, &in, &out);
	c->out0 = out;
	c->wrote = fki_chan_write(1, chan_msg, sizeof(chan_msg));
	c->atomic = in_atomic_foreign();
	c->ev1 = chan_wait(&c->echo_us);
	c->got = fki_chan_read(1, b, sizeof(b));
	c->same = c->got == sizeof(chan_msg) && !memcmp(b, chan_msg, sizeof(chan_msg));
	c->ev2 = chan_wait(&c->late_us);	/* asleep in the idle call when this one comes */
	c->late = fki_chan_read(1, b, sizeof(b));
	c->late_same = c->late == 4 && !memcmp(b, "late", 4);
	c->state1 = fki_chan_state(1, &in, &out);
	fki_chan_close(1);
	c->closed = fki_chan_read(1, b, sizeof(b));
	return 0;
}

static void t_chan(void)
{
	struct chan_run c = {};
	int err = fki_bind_cpu(0);

	if (err) {
		CHECK(0, "fki_bind_cpu(0) = %d", err);
		return;
	}
	in_foreign(chan_fn, &c, NULL);
	CHECK(!c.open && c.busy == -EBUSY && c.nochan == -ENODEV, "fki_chan_open(1) = %d, again = %d, of a channel that is not there = %d", c.open, c.busy, c.nochan);
	if (c.open)
		return;
	CHECK(c.state0 == FKI_CHAN_OPEN && c.out0, "fki_chan_state(1), a process having the device open: %#x, room for %lu bytes", c.state0, c.out0);
	CHECK(c.wrote == sizeof(chan_msg) && c.atomic, "fki_chan_write(%zu bytes) = %ld, to a reader asleep in read(); interrupts and preemption %s after it",
	      sizeof(chan_msg), c.wrote, c.atomic ? "off again" : "NOT off again");
	CHECK((c.ev1 & FKI_EVENT_CHAN(1)) && c.echo_us < 1000000 && c.same,
	      "the process writes them back: fki_idle_until(3 s) is over and fki_events() = %#x after %lld us; fki_chan_read() = %ld, %s",
	      c.ev1, c.echo_us, c.got, c.same ? "the same bytes" : "NOT the same bytes");
	CHECK((c.ev2 & FKI_EVENT_CHAN(1)) && c.late_us > 150000 && c.late_us < 1500000 && c.late_same,
	      "it writes 4 more bytes 300 ms later, the foreign CPU asleep in fki_idle_until(3 s): back, with fki_events() = %#x, after %lld us; fki_chan_read() = %ld",
	      c.ev2, c.late_us, c.late);
	CHECK(c.state1 == FKI_CHAN_OPEN && c.closed == -EBADF, "the state then: %#x; after fki_chan_close(1), fki_chan_read() = %ld", c.state1, c.closed);
}

/* ---- shared memory ---- */

/*
 * 64 KiB of the foreign kernel's contiguous memory, published as xnu.ko publishes XNU's (inside fki_enter()). The
 * process that loads this module (shmpeer.c) has another one in poll() on /dev/xnu-shm: it maps them, reads what is at
 * their start and end, writes into their second page and then signals the loading process, which is what this test
 * waits for. The withdrawal leaves the memory as it is, and a publication can follow it.
 */
#define SHM_LEN 65536UL
static const char shm_msg[] = "from the foreign kernel", shm_reply[] = "from Linux";
struct shm_run { fki_u64 pa, other; int odd, none, big, notmine, pub, busy, atomic; };

static long shm_fn(void *p)
{
	struct shm_run *s = p;

	s->odd = fki_shm_publish(s->pa + 1, PAGE_SIZE);
	s->none = fki_shm_publish(s->pa, 0);
	s->big = fki_shm_publish(s->pa, FKI_SHM_MAX + PAGE_SIZE);
	s->notmine = fki_shm_publish(s->other, PAGE_SIZE);
	s->pub = fki_shm_publish(s->pa, SHM_LEN);
	s->busy = fki_shm_publish(s->pa + SHM_LEN, PAGE_SIZE);
	s->atomic = in_atomic_foreign();
	return 0;
}

static long shm_again_fn(void *p)
{
	struct shm_run *s = p;

	return fki_shm_publish(s->pa, SHM_LEN);
}

static void t_shm(void)
{
	struct fki_region c = {};
	struct shm_run s = {};
	unsigned long own = __get_free_page(GFP_KERNEL);
	DECLARE_COMPLETION_ONSTACK(never);
	int err = own ? fki_mem_open(2 << 20, 2 << 20, 2 << 20, 2 << 20, &c) : -ENOMEM;
	char *m = c.va;
	long again, woke;

	if (err) {
		CHECK(0, "fki_mem_open(2 MiB) = %d", err);
		goto out;
	}
	memcpy(m, shm_msg, sizeof(shm_msg));
	memcpy(m + SHM_LEN - 8, "the end", 8);
	s.pa = c.pa;
	s.other = virt_to_phys((void *)own);
	in_foreign(shm_fn, &s, NULL);
	CHECK(s.odd == -EINVAL && s.none == -EINVAL && s.big == -EINVAL,
	      "fki_shm_publish() of a run that starts inside a page = %d, of no bytes = %d, of more than FKI_SHM_MAX = %d", s.odd, s.none, s.big);
	CHECK(s.notmine == -EFAULT, "of a page of Linux's own = %d", s.notmine);
	CHECK(!s.pub && s.busy == -EBUSY && s.atomic, "of 64 KiB of the foreign kernel's memory = %d, of more while they are published = %d; interrupts and preemption %s after it",
	      s.pub, s.busy, s.atomic ? "off again" : "NOT off again");
	if (s.pub)
		goto out;
	woke = wait_for_completion_interruptible_timeout(&never, 10 * HZ);	/* (nothing completes it: the peer's signal ends it) */
	CHECK(woke == -ERESTARTSYS && !memcmp(m + PAGE_SIZE, shm_reply, sizeof(shm_reply)),
	      "a process maps them and writes into their second page: at its signal%s, \"%.10s\" there", woke == -ERESTARTSYS ? "" : " (which did NOT come)", m + PAGE_SIZE);
	fki_shm_withdraw();
	CHECK(!memcmp(m, shm_msg, sizeof(shm_msg)) && !memcmp(m + PAGE_SIZE, shm_reply, sizeof(shm_reply)), "after fki_shm_withdraw(): the memory is as it was");
	again = in_foreign(shm_again_fn, &s, NULL);
	CHECK(!again, "fki_shm_publish() after the withdrawal = %ld", again);
	fki_shm_withdraw();
	fki_shm_withdraw();	/* (nothing published: nothing happens) */
out:
	if (!err)
		fki_mem_close(&c);
	free_page(own);
}

/* ---- files ---- */

static long kread(const char *name, void *buf, unsigned long len, loff_t off, loff_t *size)
{
	struct file *f = filp_open(name, O_RDONLY | O_LARGEFILE, 0);
	long r;

	if (IS_ERR(f))
		return PTR_ERR(f);
	r = kernel_read(f, buf, len, &off);
	if (size)
		*size = i_size_read(f->f_mapping->host);
	filp_close(f, NULL);
	return r;
}

struct io { void *file; int write; void *buf; unsigned long len; fki_u64 off; long r; int atomic; };

static long io_fn(void *p)
{
	struct io *o;

	for (o = p; o->buf; o++) {
		o->r = fki_file_rw(o->file, o->write, o->buf, o->len, o->off);
		o->atomic = in_atomic_foreign();
	}
	return 0;
}

static void t_file(void)
{
	unsigned char *a = vmalloc(n + 4096), *b = vmalloc(n + 8192);
	unsigned long big = 300000, i;
	fki_u64 size = ~0ULL;
	loff_t ksize = 0;
	void *f, *fw;
	long kr;

	if (!a || !b || n < big + 4096)
		goto out;
	f = fki_file_open(path, 0, &size);
	CHECK(f && size == n, "fki_file_open(a file of %lu bytes, to read): %s, size %llu", n, f ? "a handle" : "NO handle", size);
	if (!f)
		goto out;
	{
		struct io o[] = {
			{ f, 0, a, n, 0 }, { f, 0, b, 4096, n - 100 }, { f, 0, b, 4096, n }, { f, 0, b, 4096, n + (1 << 20) },
			{ f, 1, a, 4096, 0 }, { NULL, 0, b, 4096, 0 }, { }
		};

		in_foreign(io_fn, o, NULL);
		kr = kread(path, b, n, 0, NULL);
		CHECK(o[0].r == n && kr == n && !memcmp(a, b, n) && o[0].atomic,
		      "fki_file_rw(read all of it) = %ld: %s the kernel's own read of the file; interrupts and preemption %s after it",
		      o[0].r, kr == n && !memcmp(a, b, n) ? "the same bytes as" : "NOT the bytes of", o[0].atomic ? "off again" : "NOT off again");
		CHECK(o[1].r == 100, "fki_file_rw(read 4096 bytes, 100 before the end) = %ld", o[1].r);
		CHECK(o[2].r == 0 && o[3].r == 0, "fki_file_rw(read at the end, and 1 MiB past it) = %ld, %ld", o[2].r, o[3].r);
		CHECK(o[4].r < 0, "fki_file_rw(write) on a file opened to read = %ld", o[4].r);
		CHECK(o[5].r == -EBADF, "fki_file_rw() without a file = %ld", o[5].r);
	}
	fki_file_close(f);

	fw = fki_file_open(path, 1, NULL);
	CHECK(fw, "fki_file_open(the file, to write): %s", fw ? "a handle" : "NO handle");
	if (!fw)
		goto out;
	for (i = 0; i < big; i++)
		a[i] = i * 37 + (i >> 9);
	{
		struct io o[] = { { fw, 1, a, big, 5 }, { fw, 1, a, 100, n + 4096 }, { fw, 0, b, big, 5 }, { } };

		in_foreign(io_fn, o, NULL);
		CHECK(o[0].r == big && o[2].r == big && !memcmp(a, b, big), "fki_file_rw(write %lu bytes at 5) = %ld, read back = %ld: %s", big, o[0].r, o[2].r,
		      !memcmp(a, b, big) ? "the same bytes" : "NOT the same bytes");
		kr = kread(path, b, n + 8192, 0, &ksize);
		CHECK(o[1].r == 100 && ksize == n + 4196 && kr == ksize && !memcmp(b + 5, a, big) && !memcmp(b + n + 4096, a, 100) && !memchr_inv(b + n, 0, 4096),
		      "fki_file_rw(write 100 bytes 4096 past the end) = %ld: the kernel's own read finds %lld bytes (to be %lu), both writes in place, zeros between", o[1].r, ksize, n + 4196);
	}
	kr = fki_file_pwrite(fw, "pwrite", 6, 1);
	kread(path, b, 16, 0, NULL);
	CHECK(kr == 6 && !memcmp(b + 1, "pwrite", 6), "fki_file_pwrite(6 bytes at 1) = %ld: %s", kr, !memcmp(b + 1, "pwrite", 6) ? "in the file" : "NOT in the file");
	kr = fki_file_pwrite(NULL, "x", 1, 0);
	CHECK(kr == -EBADF, "fki_file_pwrite() without a file = %ld", kr);
	fki_file_close(fw);
	f = fki_file_open(path, 0, NULL);
	kr = fki_file_pwrite(f, "x", 1, 0);
	CHECK(f && kr == -EBADF, "fki_file_pwrite() on a file opened to read = %ld", kr);
	fki_file_close(f);
	fki_file_close(NULL);
	f = fki_file_open("/nonexistent/ifacetest", 0, &size);
	CHECK(!f, "fki_file_open(a path that is not there): %s", f ? "a handle" : "no handle");
	if (*dev) {
		size = ~0ULL;
		f = fki_file_open(dev, 0, &size);
		CHECK(f && size == devn, "fki_file_open(%s, a block device of %lu bytes): %s, size %llu", dev, devn, f ? "a handle" : "NO handle", size);
		if (f) {
			struct io o[] = { { f, 0, a, 4096, devn - 4096 }, { f, 0, b, 4096, devn }, { } };

			in_foreign(io_fn, o, NULL);
			kr = kread(dev, b, 4096, devn - 4096, NULL);
			CHECK(o[0].r == 4096 && kr == 4096 && !memcmp(a, b, 4096) && o[1].r == 0, "fki_file_rw(read its last 4096 bytes, and at its end) = %ld, %ld", o[0].r, o[1].r);
			fki_file_close(f);
		}
	}
out:
	vfree(a); vfree(b);
}

/* ---- firmware blobs ---- */

static void t_blob(void)
{
	unsigned char *b = vmalloc(n + 4096);
	char name[128], none[128];
	const void *data = NULL;
	unsigned long size = 0;
	void *handle = NULL;
	long kr;
	int err;

	if (!b)
		return;
	snprintf(name, sizeof(name), "/lib/firmware/%s", blob);
	snprintf(none, sizeof(none), "%s.none", blob);
	kr = kread(name, b, n + 4096, 0, NULL);
	err = fki_blob_get(blob, &data, &size, &handle);
	CHECK(!err && size == n && kr == n && data && !memcmp(data, b, n), "fki_blob_get(\"%s\") = %d: %lu bytes, %s the kernel's own read of %s (%ld bytes)",
	      blob, err, size, !err && kr == n && size == n && !memcmp(data, b, n) ? "the same as" : "NOT", name, kr);
	if (!err)
		fki_blob_put(handle);
	err = fki_blob_get(none, &data, &size, &handle);
	CHECK(err < 0, "fki_blob_get(a name that is not there) = %d", err);
	vfree(b);
}

/* ---- memory ---- */

static unsigned long free_mb(void)
{
	struct sysinfo si;

	si_meminfo(&si);
	return si.freeram >> (20 - PAGE_SHIFT);
}

static void t_mem(void)
{
	static const u32 code[] = { 0xd503245f /* bti c */, 0x52800540 /* mov w0, #42 */, 0xd65f03c0 /* ret */ };
	struct fki_region r = {}, c = {};
	unsigned long before, after;
	int err, i, v = 0, zero;

	err = fki_region_alloc(3 * PAGE_SIZE + 1, &r);
	zero = !err && !memchr_inv(r.va, 0, r.size);
	CHECK(!err && r.va && r.size == 4 * PAGE_SIZE && zero && r.pa == page_to_phys(vmalloc_to_page(r.va)),
	      "fki_region_alloc(3 pages and a byte) = %d: %llu bytes, %s, pa %#llx (its first page is at %#llx)", err, r.size, zero ? "zeroed" : "NOT zeroed",
	      r.pa, err ? 0 : (u64)page_to_phys(vmalloc_to_page(r.va)));
	if (!err) {
		memcpy((char *)r.va + 3 * PAGE_SIZE, code, sizeof(code));
		fki_icache_flush((unsigned long)r.va, r.size);
		v = ((int (*)(void))((char *)r.va + 3 * PAGE_SIZE))();
		CHECK(v == 42, "code written into its last page and called: returned %d (to be 42)", v);
		fki_region_free(&r);
	}
	before = free_mb();
	for (i = 0; i < 200 && !err; i++) {
		err = fki_region_alloc(1 << 20, &r);
		if (!err)
			fki_region_free(&r);
	}
	after = free_mb();
	CHECK(!err && after + 64 > before, "200 times fki_region_alloc(1 MiB) and fki_region_free(): free memory %lu MiB before, %lu MiB after", before, after);

	err = fki_contig_alloc(3 << 20, &c);
	zero = !err && !memchr_inv(c.va, 0, c.size);
	CHECK(!err && c.size == 4 << 20 && virt_to_phys(c.va) == c.pa && !(c.pa & ((2 << 20) - 1)) && zero,
	      "fki_contig_alloc(3 MiB) = %d: %llu bytes (a power of two) at pa %#llx, %s, va %s its address in Linux's map of memory", err, c.size, c.pa,
	      zero ? "zeroed" : "NOT zeroed", !err && virt_to_phys(c.va) == c.pa ? "is" : "is NOT");
	if (!err) {
		memset(c.va, 0xa5, c.size);
		fki_contig_free(&c);
	}
	before = free_mb();
	for (i = 0; i < 50 && !err; i++) {
		err = fki_contig_alloc(4 << 20, &c);
		if (!err) {
			memset(c.va, 0xa5, c.size);
			fki_contig_free(&c);
		}
	}
	after = free_mb();
	CHECK(!err && after + 64 > before, "50 times fki_contig_alloc(4 MiB), written, and fki_contig_free(): free memory %lu MiB before, %lu MiB after (the last result %d)", before, after, err);
}

/* ---- the foreign kernel's memory: Linux's pages, handed over and given back ---- */

/* An fki parameter's number, as a process reads it; -1 when it cannot be read */
static long fki_param(const char *name)
{
	char p[64], buf[24] = "";
	struct file *f;
	long v = -1;
	loff_t pos = 0;

	snprintf(p, sizeof(p), "/sys/module/fki/parameters/%s", name);
	f = filp_open(p, O_RDONLY, 0);
	if (IS_ERR(f))
		return -1;
	if (kernel_read(f, buf, sizeof(buf) - 1, &pos) <= 0 || kstrtol(strim(buf), 10, &v))
		v = -1;
	filp_close(f, NULL);
	return v;
}

/*
 * A page of Linux's own in [from, to) of physical memory, which Linux cannot move (it is on no list and in no mapping,
 * and has a holder): movable pages are asked for until one is from there, and the others given back.
 */
static struct page *page_in(phys_addr_t from, phys_addr_t to)
{
	struct page *pg, *next, *hit = NULL;
	LIST_HEAD(others);

	while (!hit && (pg = alloc_page(GFP_HIGHUSER_MOVABLE | __GFP_NORETRY | __GFP_NOWARN))) {
		if (page_to_phys(pg) >= from && page_to_phys(pg) < to)
			hit = pg;
		else
			list_add(&pg->lru, &others);
	}
	list_for_each_entry_safe(pg, next, &others, lru) {
		list_del(&pg->lru);
		__free_page(pg);
	}
	return hit;
}

struct mem_call { struct fki_region *r; fki_u64 pa, len; int take; };
static long mem_fn(void *p)
{
	struct mem_call *c = p;

	return c->take ? fki_mem_take(c->r, c->pa, c->len) : fki_mem_give(c->r, c->pa, c->len);
}
static long mem_call(struct fki_region *r, fki_u64 pa, fki_u64 len, int take)
{
	struct mem_call c = { r, pa, len, take };

	return in_foreign(mem_fn, &c, NULL);
}

/* The MiB of a range that are the foreign kernel's, by fki_mem_held(), all of them zeroed or not; *gap: the first page that is not */
static long held_mb(const struct fki_region *r, bool *zero, fki_u64 *gap)
{
	fki_u64 off, len, sum = 0;
	int v;

	*zero = true;
	*gap = 0;
	for (off = 0; off < r->size; off += len) {
		v = fki_mem_held(r, r->pa + off, &len);
		if (v < 0 || !len || len > r->size - off)
			return -1;
		if (v) {
			sum += len;
			*zero = *zero && !memchr_inv((char *)r->va + off, 0, len);
		} else if (!*gap) {
			*gap = r->pa + off;
		}
	}
	return sum >> 20;
}

/* A piece of len bytes of the range, on a multiple of len, that Linux has and gives up, taken: where it is, or 0 */
static fki_u64 take_some(struct fki_region *r, fki_u64 len)
{
	fki_u64 pa, n;

	for (pa = r->pa; pa < r->pa + r->size; pa += len)
		if (!fki_mem_held(r, pa, &n) && n >= len && !mem_call(r, pa, len, 1))
			return pa;
	return 0;
}

/*
 * A range of 160 MiB: 96 of them or some more handed over at the start, more taken and given back, a second foreign kernel's
 * beside it, all of it Linux's again at the end, a page the host still held once that is let go; then with a page in it that
 * Linux cannot move, which costs what is around it until it is free. In a zone of movable pages (movablecore=) all of this is certain. Elsewhere Linux gives a pageblock up
 * whole or not at all, only whole ones can be given to it, and it may put something there that it cannot move.
 */
static void t_pages(void)
{
	unsigned long m = 1 << 20, some, around;
	struct fki_region c = {}, d = {};
	fki_u64 gap, dgap, len = 0, base, hole;
	struct page *pg;
	bool zero, dzero, movable;
	long r[6], mb, dmb;
	int err;

	CHECK(fki_mem_open(0, 2 * m, 2 * m, 2 * m, &c) == -EINVAL && fki_mem_open(4 * m, 2 * m, 4 * m, 4 * m, &c) == -EINVAL &&
	      fki_mem_open(2 * m, 4 * m, 2 * m, 4 * m, &c) == -EINVAL && fki_mem_open(2 * m, 2 * m, 4 * m, 2 * m, &c) == -EINVAL,
	      "fki_mem_open() with no head, or head, min, want and max out of order = -EINVAL");
	err = fki_mem_open(8 * m, 64 * m, 96 * m, 160 * m, &c);
	CHECK(!err && c.size == 160 * m && !(c.pa & (32 * m - 1)) && virt_to_phys(c.va) == c.pa,
	      "fki_mem_open(8 MiB in one piece, 64 to 96 MiB, of 160) = %d: %llu MiB at pa %#llx, va %s its address in Linux's map of memory", err, c.size >> 20,
	      c.pa, !err && virt_to_phys(c.va) == c.pa ? "is" : "is NOT");
	if (err)
		return;
	base = c.pa;
	movable = page_zonenum(phys_to_page(base)) == ZONE_MOVABLE;
	some = movable ? 4 * m : pageblock_nr_pages << PAGE_SHIFT;
	around = movable ? 2 * m : some;
	mb = held_mb(&c, &zero, &gap);
	err = fki_mem_held(&c, base, &len);
	CHECK(mb >= 96 && mb < 128 && zero && err == 1 && len >= 32 * m && fki_param("held_mb") == mb && gap,
	      "%ld MiB of it are the foreign kernel's (held_mb: %ld), %s, the first %llu in one piece", mb, fki_param("held_mb"), zero ? "zeroed" : "NOT zeroed", len >> 20);
	CHECK(fki_mem_held(&c, base + c.size, &len) == -EFAULT, "whose the page past the end is = -EFAULT");

	gap = take_some(&c, some);
	CHECK(gap && !memchr_inv(phys_to_virt(gap), 0, some) && fki_param("held_mb") == mb + (some >> 20), "%lu MiB more of it: at pa %#llx, zeroed (held_mb: %ld)",
	      some >> 20, gap, fki_param("held_mb"));
	if (!gap) {
		fki_mem_close(&c);
		return;
	}
	memset(phys_to_virt(gap), 0xa5, some);
	r[0] = mem_call(&c, gap, PAGE_SIZE, 1);
	r[1] = mem_call(&c, gap + PAGE_SIZE, PAGE_SIZE, 0);
	r[2] = movable ? mem_call(&c, gap, some, 0) : -EINVAL;
	r[3] = movable ? mem_call(&c, gap + PAGE_SIZE, PAGE_SIZE, 1) : 0;
	CHECK(r[0] == -EINVAL && r[1] == (movable ? 0 : -EOPNOTSUPP) && r[2] == -EINVAL && !r[3] && !memchr_inv(phys_to_virt(gap + PAGE_SIZE), movable ? 0 : 0xa5, PAGE_SIZE),
	      "a page of them again = %ld; one page of them given back = %ld%s", r[0], r[1], movable ? ", all of them with it = -EINVAL, it taken again = 0, zeroed" : "");
	r[0] = mem_call(&c, gap, some, 0);
	r[1] = fki_mem_held(&c, gap, &len);
	r[2] = mem_call(&c, gap, some, 1);
	CHECK(!r[0] && !r[1] && len >= some && (r[2] ? r[2] == -EBUSY && !movable : !memchr_inv(phys_to_virt(gap), 0, some)), "the %lu MiB given back = %ld, and taken again = %ld%s",
	      some >> 20, r[0], r[2], r[2] ? ": Linux has something of its own there now" : ", zeroed");
	mb = fki_param("held_mb");
	r[0] = mem_call(&c, base + c.size, PAGE_SIZE, 1);
	r[1] = mem_call(&c, base + c.size, PAGE_SIZE, 0);
	r[2] = mem_call(&c, base + 1, PAGE_SIZE, 0);
	r[3] = mem_call(&c, base, 0, 0);
	CHECK(r[0] == -EFAULT && r[1] == -EFAULT && r[2] == -EINVAL && r[3] == -EINVAL,
	      "a page past the end taken = %ld, given back = %ld; not on a page's boundary = %ld, of no bytes = %ld", r[0], r[1], r[2], r[3]);

	memset(c.va, 0xa5, 8 * m);
	err = fki_mem_open(8 * m, 8 * m, 8 * m, 8 * m, &d);
	dmb = err ? -1 : held_mb(&d, &dzero, &dgap);
	CHECK(!err && dmb == 8 && dzero && fki_mem_held(&c, d.pa, &len) != 1 && fki_param("held_mb") == mb + 8,
	      "8 MiB for another foreign kernel meanwhile = %d: at pa %#llx, none of the first one's, zeroed (held_mb: %ld)", err, d.pa, fki_param("held_mb"));
	if (!err)
		fki_mem_close(&d);
	CHECK(!memchr_inv(c.va, 0xa5, 8 * m) && fki_param("held_mb") == mb, "that one gone: the first one's memory is as it was (held_mb: %ld)", fki_param("held_mb"));

	/* the host keeps a page of it past the end, as a program does that shows the last frame */
	pg = phys_to_page(base + 40 * m);
	get_page(pg);
	memset(page_address(pg), 0x3c, PAGE_SIZE);
	fki_mem_close(&c);
	CHECK(fki_param("held_mb") == 0 && page_count(pg) == 1, "closed, with a page of it held by the host: held_mb is %ld, the page has %d reference",
	      fki_param("held_mb"), page_count(pg));
	hole = ALIGN_DOWN(page_to_phys(pg), around);
	err = fki_mem_open(8 * m, 64 * m, 160 * m, 160 * m, &c);
	r[0] = err ? err : fki_mem_held(&c, hole, &len);
	r[1] = err ? err : mem_call(&c, hole, around, 1);
	CHECK(!err && c.pa == base && !r[0] && len >= around && r[1] == -EBUSY && !memchr_inv(page_address(pg), 0x3c, PAGE_SIZE),
	      "the next foreign kernel starts = %d, without the %lu MiB around that page (asked for: %ld), which is as it was", err, around >> 20, r[1]);
	put_page(pg);
	if (!err) {
		r[2] = mem_call(&c, hole, around, 1);
		CHECK(r[2] ? r[2] == -EBUSY && !movable : !memchr_inv(phys_to_virt(hole), 0, around), "the page let go of: Linux has it, and gives it up = %ld", r[2]);
		fki_mem_close(&c);
	}
	CHECK(fki_param("held_mb") == 0, "closed: held_mb is %ld", fki_param("held_mb"));

	pg = page_in(base + 64 * m, base + 96 * m);
	CHECK(pg, "a page of Linux's in the range%s", pg ? "" : ": none to be had");
	if (!pg)
		return;
	memset(page_address(pg), 0x5a, PAGE_SIZE);
	hole = ALIGN_DOWN(page_to_phys(pg), around);
	err = fki_mem_open(8 * m, 160 * m, 160 * m, 160 * m, &c);
	CHECK(err == -EBUSY && fki_param("held_mb") == 0, "160 MiB of 160, with that page there = %d (held_mb: %ld)", err, fki_param("held_mb"));
	if (!err)
		fki_mem_close(&c);
	err = fki_mem_open(8 * m, 64 * m, 160 * m, 160 * m, &c);
	CHECK(!err && c.pa == base, "64 MiB of them or more = %d: the range at pa %#llx again", err, c.pa);
	if (!err) {
		mb = held_mb(&c, &zero, &gap);
		err = fki_mem_held(&c, hole, &len);
		CHECK(mb >= 64 && zero && !err && len >= around, "%ld MiB, %s, and not the %lu at %#llx, where that page is", mb, zero ? "zeroed" : "NOT zeroed", around >> 20, hole);
		r[0] = mem_call(&c, page_to_phys(pg), PAGE_SIZE, 1);
		r[1] = !memchr_inv(page_address(pg), 0x5a, PAGE_SIZE);
		__free_page(pg);
		r[2] = mem_call(&c, hole, around, 1);
		r[3] = held_mb(&c, &zero, &gap);
		CHECK(r[0] == -EBUSY && r[1] && (r[2] ? r[2] == -EBUSY && !movable : r[3] == mb + (around >> 20)) && zero, "that page taken = %ld, and it is %s; what is around it once Linux is done with it = %ld: %ld MiB, %s",
		      r[0], r[1] ? "as it was" : "NOT as it was", r[2], r[3], zero ? "zeroed" : "NOT zeroed");
		fki_mem_close(&c);
	} else {
		__free_page(pg);
	}
	CHECK(fki_param("held_mb") == 0, "closed: held_mb is %ld", fki_param("held_mb"));
}

/* fki.ko was loaded with a carve-out (carve_base=, carve_mb=) that run.sh chose to be refused: want is the error */
static void t_carve(void)
{
	struct fki_region c = {};
	int err = fki_mem_open(2 << 20, 2 << 20, 2 << 20, 2 << 20, &c);

	CHECK(err == want, "fki_mem_open(2 MiB) with that carve-out = %d (to be %ld)", err, want);
	if (!err)
		fki_mem_close(&c);
}

/* ---- kernel faults of the foreign kernel ---- */

static struct fault { unsigned long calls, far, esr, pc, pstate, x0; } flt;

static int fault_handler(unsigned long far, unsigned long esr, void *regs)
{
	flt.calls++;
	flt.far = far;
	flt.esr = esr;
	flt.pc = fki_regs_pc(regs);
	flt.pstate = fki_regs_pstate(regs);
	flt.x0 = fki_regs_reg(regs, 0);
	fki_regs_set_reg(regs, 1, 0x600d);
	fki_regs_set_pc(regs, flt.pc + 4);	/* go on after the instruction */
	return 0;
}

static long peek_fn(void *p)
{
	return ifacetest_peek((unsigned long)p);
}

static long undef_fn(void *p)
{
	return ifacetest_undef();
}

static void t_fault(void)
{
	unsigned long r;
	int err, again;

	err = fki_fault_register(0, PAGE_SIZE, fault_handler);
	again = fki_fault_register(0, PAGE_SIZE, fault_handler);
	CHECK(!err && again == -EBUSY, "fki_fault_register() = %d, a second one = %d", err, again);
	if (err)
		return;
	flt = (struct fault){ };
	r = in_foreign(peek_fn, (void *)0x10, NULL);
	CHECK(flt.calls == 1 && flt.far == 0x10 && flt.pc == (unsigned long)ifacetest_peek_insn && flt.x0 == 0x10 && ESR_ELx_EC(flt.esr) == ESR_ELx_EC_DABT_CUR,
	      "a load from address 0x10 in the registered range, inside fki_enter(): the handler was called %lu time(s) with far %#lx, esr %#lx, pc %s the load, x0 %#lx",
	      flt.calls, flt.far, flt.esr, flt.pc == (unsigned long)ifacetest_peek_insn ? "at" : "NOT at", flt.x0);
	CHECK((flt.pstate & (PSR_MODE_MASK | PSR_I_BIT)) == ((is_kernel_in_hyp_mode() ? PSR_MODE_EL2h : PSR_MODE_EL1h) | PSR_I_BIT),
	      "fki_regs_pstate() = %#lx: Linux's own exception level (EL%d) with its interrupts off", flt.pstate, is_kernel_in_hyp_mode() ? 2 : 1);
	CHECK(r == 0x600d, "after it the code went on where fki_regs_set_pc() said, with the register fki_regs_set_reg() wrote: %#lx (to be 0x600d)", r);
	fki_fault_unregister();

	err = fki_fault_register((unsigned long)ifacetest_peek, (unsigned long)ifacetest_peek + 32, fault_handler);
	CHECK(!err, "fki_fault_unregister(), then fki_fault_register() for the range of the code = %d", err);
	if (err)
		return;
	flt = (struct fault){ };
	r = in_foreign(peek_fn, (void *)0x18, NULL);
	CHECK(flt.calls == 1 && flt.far == 0x18 && r == 0x600d, "a fault at an address outside the range, from code inside it: the handler was called %lu time(s), far %#lx", flt.calls, flt.far);
	fki_fault_unregister();
}

/* an exception that is not an abort, in the registered range (fki's probe of die(); run.sh checks that fki has it) */
static void t_undef(void)
{
	unsigned long r;
	int err;

	err = fki_fault_register((unsigned long)ifacetest_undef, (unsigned long)ifacetest_undef + 32, fault_handler);
	if (err) {
		CHECK(0, "fki_fault_register() = %d", err);
		return;
	}
	flt = (struct fault){ };
	r = in_foreign(undef_fn, NULL, NULL);
	CHECK(flt.calls == 1 && flt.far == 0 && flt.pc == (unsigned long)ifacetest_undef_insn && r == 0x600d,
	      "an undefined instruction in the registered range, inside fki_enter(): the handler was called %lu time(s) with far %#lx, esr %#lx, pc %s the instruction; the code went on with %#lx",
	      flt.calls, flt.far, flt.esr, flt.pc == (unsigned long)ifacetest_undef_insn ? "at" : "NOT at", r);
	fki_fault_unregister();
}

/* ---- the FP/SIMD registers (fpload.c loads this module with its own registers set, and looks at them after) ---- */

static long fp_fn(void *p)
{
	ifacetest_simd(0xee);
	fki_yield();					/* Linux runs, and the registers are the foreign kernel's again after */
	ifacetest_simd(0xdd);
	fki_idle_until(fki_counter() + div64_u64(fki_counter_frequency(), 500), 2 * NSEC_PER_MSEC, NULL);
	ifacetest_simd(0xcc);
	return 0;
}

static void t_fp(void)
{
	in_foreign(fp_fn, NULL, NULL);
	pr_info("ifacetest: inside fki_enter() every FP/SIMD register, FPSR and FPCR were written three times, with fki_yield() and fki_idle_until() between\n");
}

/*
 * The top foreign window as xnu.ko's mode 3 uses it (run_m2b): the level-1 table that maps XNU's kernel range, that
 * range's entries in it left empty by Linux, and a level-2 table of blocks plugged into one of them, through which
 * memory reads back what Linux's own map of it holds (and the other way). In the host's granule: 4K (an L1 entry maps
 * 1 GiB, L2 blocks are 2 MiB, 512 entries a table) or 16K (64 GiB, 32 MiB, 2048 entries).
 */
/* xnu-ko's XNU_VA_LO..XNU_VA_HI for the host's granule: a 16 KB kernel's range is 64 GiB lower (Linux holds L1[2047]) */
#define XNU_KVA_LO (PAGE_SHIFT == 14 ? 0xffffffd000000000UL : 0xffffffe000000000UL)
#define XNU_KVA_HI (PAGE_SHIFT == 14 ? 0xffffffec00000000UL : 0xfffffffc00000000UL)
static void t_window(void)
{
	const unsigned int bits = PAGE_SHIFT - 3, l1_shift = PAGE_SHIFT + 2 * bits, l2_shift = PAGE_SHIFT + bits;
	const unsigned long n = 1UL << bits, block = 1UL << l2_shift;
	const unsigned int first = (XNU_KVA_LO >> l1_shift) & (n - 1), last = ((XNU_KVA_HI - 1) >> l1_shift) & (n - 1);
	struct fki_region t = {}, m = {};
	unsigned long long *l1 = NULL, *l2;
	volatile u64 *w;
	fki_u64 l1_pa = 0;
	unsigned int i, used = 0;
	int err, err2 = -1, back = 0, fwd = 0;

	err = fki_window_l1(XNU_KVA_LO, &l1, &l1_pa);
	CHECK(!err && l1 && l1_pa == virt_to_phys(l1),
	      "fki_window_l1(XNU's kernel range) = %d: the level-1 table at pa %#llx (%lu KiB pages: %lu entries of %lu GiB)",
	      err, l1_pa, PAGE_SIZE >> 10, n, (1UL << l1_shift) >> 30);
	if (err)
		return;
	for (i = first; i <= last; i++)
		used += !!READ_ONCE(l1[i]);
	CHECK(!used, "L1[%u..%u], XNU's kernel range: %u of them in use by Linux", first, last, used);
	for (i = 0; i < n; i++)	/* what Linux has in that table, for the record */
		if (READ_ONCE(l1[i]))
			pr_info("ifacetest: L1[%u] (from %#lx) is Linux's: %#llx\n", i, (XNU_KVA_LO & ~((1UL << l1_shift) * n - 1)) | ((unsigned long)i << l1_shift), l1[i]);
	if (READ_ONCE(l1[first]))	/* the round trip below needs the range's first entry */
		return;
	err = fki_contig_alloc(PAGE_SIZE, &t);
	if (!err)
		err2 = fki_contig_alloc(block, &m);
	CHECK(!err && !err2 && !(m.pa & (block - 1)),
	      "a table page and a block of memory (%lu MiB) from fki_contig_alloc() = %d, %d: the block at pa %#llx, %saligned to its size",
	      block >> 20, err, err2, m.pa, m.pa & (block - 1) ? "NOT " : "");
	if (!err && !err2 && !(m.pa & (block - 1))) {
		l2 = t.va;
		/* a block: normal memory (Linux's MAIR index 0), inner shareable, accessed, EL1 read-write, never executable */
		l2[(XNU_KVA_LO >> l2_shift) & (n - 1)] = m.pa | BIT_ULL(54) | BIT_ULL(53) | BIT_ULL(10) | (3ULL << 8) | 1;
		fki_window_set(&l1[first], t.pa | 3);
		w = (volatile u64 *)XNU_KVA_LO;
		w[0] = 0x5eed0001;
		w[block / 8 - 1] = 0x5eed0002;
		back = ((u64 *)m.va)[0] == 0x5eed0001 && ((u64 *)m.va)[block / 8 - 1] == 0x5eed0002;
		((u64 *)m.va)[1] = 0x5eed0003;
		fwd = w[1] == 0x5eed0003;
		fki_window_set(&l1[first], 0);
		CHECK(back && fwd, "L1[%u] -> an L2 table with one %lu MiB block: written through the window, %s in Linux's map; written there, %s through the window",
		      first, block >> 20, back ? "read back" : "NOT read back", fwd ? "read back" : "NOT read back");
		CHECK(!READ_ONCE(l1[first]), "L1[%u] empty again after fki_window_set(0)", first);
	}
	if (!err2)
		fki_contig_free(&m);
	if (!err)
		fki_contig_free(&t);
}

/* ---- the host's sleep ---- */

/*
 * A foreign kernel on up to three CPUs, the first of them this task (a process's, as xnu.ko's first is: the freezer has to
 * take it), idling, yielding and computing, while someone else suspends the host (tools/qemu-smoke/init-iface.c). For
 * every sleep: slept() is told once, with no CPU inside, and no CPU gets back inside after it before it was told.
 * With hold the last one stays inside once Linux tells of the suspend, before fki is told, and fki has to refuse it. Not
 * earlier: what Linux does before that (its sync) may be put on the CPU that is held, and wait for it.
 */
#define SLEEPERS 3
static struct sleeper { int cpu, inside, late; unsigned long calls, after; long hc_err; u64 last; void *stack, *top; } sleepers[SLEEPERS];
static struct { int n, inside, irqs_on, order; u64 ms; } told;
static int sleepers_n, sleepers_go, hold_now, holds;

static int hold_event(struct notifier_block *nb, unsigned long event, void *unused)
{
	int in;

	if (event == PM_SUSPEND_PREPARE) {
		WRITE_ONCE(hold_now, 1);
		read_poll_timeout(READ_ONCE, in, in, 100, USEC_PER_SEC, false, holds);
	}
	return NOTIFY_OK;
}
static struct notifier_block hold_nb = { .notifier_call = hold_event, .priority = 1 };	/* fki's is 0 */

static void slept_fn(fki_u64 from, fki_u64 to)
{
	int i;

	for (i = 0; i < sleepers_n; i++)
		told.inside += READ_ONCE(sleepers[i].inside);
	told.irqs_on += !irqs_disabled();
	told.order += to <= from;
	told.ms += div64_u64((to - from) * 1000, fki_counter_frequency());
	WRITE_ONCE(told.n, told.n + 1);
}

static long sleeper_loop(void *p)
{
	struct sleeper *s = p;
	const u64 f = fki_counter_frequency();
	char req[8] = "ping", reply[8];
	int seen = 0;

	s->last = fki_counter();
	WRITE_ONCE(s->inside, 1);
	while (READ_ONCE(sleepers_go)) {
		bool call = hc && !s->cpu;
		u64 now;

		if (s->cpu == sleepers_n - 1 && s->calls == 100)
			cmpxchg(&go, 1, 2);
		else if (s->calls % 3 == 0)
			udelay(300);
		while (s->cpu == sleepers_n - 1 && READ_ONCE(hold_now) && READ_ONCE(go) && fki_counter() - s->last < 30 * f) {
			WRITE_ONCE(holds, 1);
			cpu_relax();
		}
		WRITE_ONCE(s->inside, 0);
		smp_mb();
		if (call) {
			long r = fki_hostcall(req, sizeof(req), reply, sizeof(reply));

			if (r != sizeof(reply) && r != -ENODEV)	/* (no service yet, or none any more) */
				s->hc_err = r;
			fki_idle_until(fki_counter() + f / 1000, NSEC_PER_MSEC, NULL);
		} else if (s->calls & 1) {
			fki_idle_until(fki_counter() + f / 200, 5 * NSEC_PER_MSEC, NULL);
		} else {
			fki_yield();
		}
		WRITE_ONCE(s->inside, 1);
		now = fki_counter();
		if (!reg)
			;
		else if (READ_ONCE(told.n) != seen)
			s->after = 0, seen = READ_ONCE(told.n);
		else if (!call && now - s->last > 2 * f && !hold)
			s->late++;	/* away for as long as a sleep, and not told of one */
		s->last = now;
		s->calls++;
		s->after++;
	}
	WRITE_ONCE(s->inside, 0);
	return 0;
}

static int sleeper_fn(void *arg)
{
	struct sleeper *s = arg;

	in_foreign_on(s->top, sleeper_loop, s, NULL);
	while (!fki_thread_should_stop())
		fki_msleep(1);
	return 0;
}

static int sleep_end_fn(void *arg)	/* the end: all sleeps told, go written 0 or the time over, and half a second more */
{
	unsigned int ms;

	for (ms = 0; ms < secs * 1000 && READ_ONCE(go) && !(want && READ_ONCE(told.n) >= want); ms += 10)
		fki_msleep(10);
	fki_msleep(500);
	WRITE_ONCE(sleepers_go, 0);
	while (!fki_thread_should_stop())
		fki_msleep(1);
	return 0;
}

static void t_suspend(void)
{
	void *th[SLEEPERS] = {}, *end;
	int i, err;

	sleepers_n = min(SLEEPERS, fki_num_cpus());
	err = fki_bind_cpu(0);
	CHECK(!err, "fki_bind_cpu(0) = %d", err);
	for (i = 0; i < sleepers_n; i++) {
		sleepers[i].cpu = i;
		sleepers[i].stack = vzalloc(4 * THREAD_SIZE);
		if (!sleepers[i].stack)
			goto out;
		sleepers[i].top = PTR_ALIGN(sleepers[i].stack, 2 * THREAD_SIZE) + THREAD_SIZE;
	}
	if (reg) {
		err = fki_suspend_register(slept_fn);
		CHECK(!err && fki_suspend_register(slept_fn) == -EBUSY, "fki_suspend_register() = %d, and a second one is refused", err);
	}
	if (hold) {
		err = register_pm_notifier(&hold_nb);
		CHECK(!err, "register_pm_notifier() = %d", err);
	}
	sleepers_go = 1;
	for (i = 1; i < sleepers_n; i++)
		th[i] = fki_thread_start(sleeper_fn, &sleepers[i], i, "ifacetest-cpu");
	end = fki_thread_start(sleep_end_fn, NULL, fki_num_cpus() - 1, "ifacetest-end");
	if (!end)
		sleepers_go = 0;
	in_foreign_on(sleepers[0].top, sleeper_loop, &sleepers[0], NULL);
	fki_thread_stop(end);
	for (i = 1; i < sleepers_n; i++)
		fki_thread_stop(th[i]);
	if (hold)
		unregister_pm_notifier(&hold_nb);
	if (reg)
		fki_suspend_unregister();
	CHECK(holds == hold, "a CPU that stayed inside for the suspend: %d", holds);
	CHECK(told.n == want, "told of %d sleeps (to be %ld), %llu ms of the counter in all", told.n, want, told.ms);
	CHECK(!told.inside && !told.irqs_on && !told.order, "as it was told: %d CPUs inside, %d times with interrupts on, %d times a sleep that ends before it begins",
	      told.inside, told.irqs_on, told.order);
	for (i = 0; i < sleepers_n; i++)
		CHECK(sleepers[i].after && !sleepers[i].late && !sleepers[i].hc_err, "the foreign kernel's CPU %d: %lu calls, %lu of them since the last sleep; %d times back inside after a sleep it was not told of%s%ld",
		      i, sleepers[i].calls, sleepers[i].after, sleepers[i].late, hc && !i ? "; its host calls' error: " : "; ", sleepers[i].hc_err);
out:
	for (i = 0; i < sleepers_n; i++)
		vfree(sleepers[i].stack);
}

/* ---- a foreign kernel that goes wrong ---- */

/*
 * What a foreign CPU does wrong, as instructions on a page the guard's cut() can write over. The CPU comes out either
 * because the guard finds it (cut) or by the exception it takes (out: from an exception Linux would panic over;
 * neither: through the handler of fki_fault_register), and Linux goes on as if nothing had been. The loops are of two
 * branches: one that jumps to itself QEMU's TCG goes on running after its instructions have changed (seen with 8.2: the
 * translated block is chained to itself; not with -d nochain).
 */
struct wrong { const char *what; int cut, out; u32 code[8]; };
static const struct wrong wrongs[] = {
	{ "spins", 1, 0, { 0x14000001, 0x17ffffff } },					/* b .+4; b .-4 */
	{ "waits for an event that does not come", 1, 0, { 0xd503205f, 0x14000001, 0x17fffffe } },	/* wfe; b .+4; b .-8 */
	{ "spins with its own exception vectors", 1, 0, { 0x10000000, 0xd518c000, 0xd5033fdf, 0x14000001, 0x17ffffff } },	/* adr x0, .; msr vbar_el1, x0; isb; b .+4; b .-4 */
	{ "uses up its stack", 0, 1, { 0xa9bf7bfd, 0x17ffffff } },			/* stp x29, x30, [sp, #-16]!; b .-4 */
	{ "has no stack", 0, 1, { 0xd2820100, 0x9100001f, 0xf94007e0, 0x14000000 } },	/* mov x0, #0x1008; mov sp, x0; ldr x0, [sp, #8]; b . */
	{ "returns to an illegal state", 0, 1,		/* SPSR_EL1.IL: mrs x0, currentel; orr #0x3c0, #1, #0x100000; msr spsr_el1, x0; adr x0, .; msr elr_el1, x0; eret */
	  { 0xd5384240, 0xb27a0c00, 0xb2400000, 0xb26c0000, 0xd5184000, 0x10000000, 0xd5184020, 0xd69f03e0 } },
	{ "jumps to an address that is none", 0, 0, { 0xd2c82820, 0xf2882800, 0xd61f0000 } },	/* x0 = 0x414100004140; br x0 */
	{ "runs an undefined instruction", 0, 0, { 0 } },
};
void ifacetest_run(void *code, void *sp, const struct fki_pac_keys *keys);
void ifacetest_out(void);
static struct fki_region gcode;
static struct { int cuts, outs, faults; } gd;

static void g_code_flush(void)
{
	unsigned long a, va = (unsigned long)gcode.va;

	for (a = va; a < va + gcode.size; a += 16)	/* (the smallest line there is) */
		asm volatile("dc cvau, %0" : : "r" (a) : "memory");
	fki_icache_flush(va, gcode.size);
}

/* Everything into a loop of the first two instructions, the way out behind them, the loop there (as xnu.ko's cut_text) */
static void g_cut(void)
{
	u32 *p = gcode.va;
	int i;

	gd.cuts++;
	WRITE_ONCE(p[0], 0x14000001);			/* b .+4 */
	for (i = 1; i < gcode.size / 4; i++)
		WRITE_ONCE(p[i], 0x14000000 | (-i & 0x3ffffff));	/* b p */
	g_code_flush();
	sev();
	p[2] = 0x58000050;		/* ldr x16, .+8 */
	p[3] = 0xd61f0200;		/* br x16 */
	*(u64 *)&p[4] = (u64)ifacetest_out;
	g_code_flush();
	WRITE_ONCE(p[0], 0x14000002);			/* b .+8 */
	g_code_flush();
}

static unsigned long g_out(void) { gd.outs++; return (unsigned long)ifacetest_out; }
static const struct fki_guard_ops g_ops = { .cut = g_cut, .out = g_out };

static int g_fault(unsigned long far, unsigned long esr, void *regs)
{
	gd.faults++;
	fki_regs_set_pc(regs, (unsigned long)ifacetest_out);
	return 0;
}

struct g_cpu { void *stack, *top; int cpu; unsigned long back; s64 ms; int ok; };

/* the page's code at off, on this CPU, until it is thrown out; whether this CPU is Linux's again as it was */
static void g_run(struct g_cpu *g, unsigned long off)
{
	u64 vbar = read_sysreg(vbar_el1), sctlr = read_sysreg(sctlr_el1), key = read_sysreg_s(SYS_APIAKEYLO_EL1);
	struct task_struct *task = current;
	int pre = preempt_count();
	ktime_t t0 = ktime_get();

	ifacetest_run(gcode.va + off, g->top, &foreign);
	g->ms = ktime_ms_delta(ktime_get(), t0);
	g->ok = !irqs_disabled() && preempt_count() == pre && !in_nmi() && current == task && read_sysreg(vbar_el1) == vbar &&
		read_sysreg(sctlr_el1) == sctlr && read_sysreg_s(SYS_APIAKEYLO_EL1) == key;
	WRITE_ONCE(g->back, 1);
}

static int g_other_fn(void *arg)
{
	g_run(arg, 1024);
	while (!fki_thread_should_stop())
		fki_msleep(1);
	return 0;
}

static long polite_fn(void *p)			/* 3 s inside with a call every 100 ms or so */
{
	u64 f = fki_counter_frequency(), end = fki_counter() + 3 * f, next;

	while (fki_counter() < end) {
		for (next = fki_counter() + f / 10; fki_counter() < next; )
			cpu_relax();
		fki_yield();
	}
	return 0;
}

static void t_guard(void)
{
	static struct g_cpu g[2];
	int i, err, again;
	void *th;

	err = fki_bind_cpu(0);
	if (!err)
		err = fki_region_alloc(PAGE_SIZE, &gcode);
	for (i = 0; i < 2 && !err; i++) {
		g[i].stack = vzalloc(4 * THREAD_SIZE);
		if (!g[i].stack)
			err = -ENOMEM;
		else	/* (the stack is the lower half of its block; below it is a guard, as below XNU's) */
			g[i].top = PTR_ALIGN(g[i].stack, 2 * THREAD_SIZE) + THREAD_SIZE;
	}
	if (!err)
		err = fki_fault_register(0, PAGE_SIZE, g_fault);
	CHECK(!err, "what the test needs: %d", err);
	if (err)
		return;
	for (i = 0; i < ARRAY_SIZE(wrongs); i++) {
		const struct wrong *w = &wrongs[i];

		memset(&gd, 0, sizeof(gd));
		g[0].back = g[1].back = 0;
		memset(gcode.va, 0, gcode.size);
		memcpy(gcode.va, w->code, sizeof(w->code));
		memcpy(gcode.va + 1024, wrongs[1].code, 12);		/* the other CPU: waits for what the first one holds */
		g_code_flush();
		if (noguard && i != noguard - 1)
			continue;
		if (!noguard) {
			err = fki_guard_start(2, 1000, &g_ops);
			again = fki_guard_start(2, 1000, &g_ops);
			if (err || again != -EBUSY)
				CHECK(0, "fki_guard_start() = %d, a second one = %d", err, again);
		}
		th = w->cut ? fki_thread_start(g_other_fn, &g[1], 1, "ifacetest-cpu") : NULL;
		g_run(&g[0], 0);
		if (th)
			until(&g[1].back, 1000);
		CHECK(g[0].ok && (!th || (g[1].back && g[1].ok)), "a foreign CPU that %s: back after %lld ms, Linux's state %s%s",
		      w->what, g[0].ms, g[0].ok ? "as it was" : "CHANGED", !th ? "" : !g[1].back ? "; the other foreign CPU is NOT back" :
		      g[1].ok ? "; the other foreign CPU too" : "; the other foreign CPU's CHANGED");
		CHECK(gd.cuts == w->cut && gd.outs == w->out && gd.faults == (!w->cut && !w->out), "  by cut() %d, out() %d, the fault handler %d times",
		      gd.cuts, gd.outs, gd.faults);
		if (th)
			fki_thread_stop(th);
		fki_guard_stop();
	}
	fki_fault_unregister();
	memset(&gd, 0, sizeof(gd));
	err = fki_guard_start(2, 1000, &g_ops);
	in_foreign(polite_fn, NULL, NULL);
	CHECK(!err && !gd.cuts, "a foreign CPU that is inside for 3 s and calls every 100 ms, the limit 1 s: %s", gd.cuts ? "CUT OFF" : "left alone");
	fki_guard_stop();
	for (i = 0; i < 2; i++)
		vfree(g[i].stack);
	fki_region_free(&gcode);
}

static const struct { const char *name; void (*fn)(void); } tests[] = {
	{ "enter", t_enter }, { "clock", t_clock }, { "idle", t_idle }, { "cpus", t_cpus }, { "net", t_net }, { "netwake", t_netwake },
	{ "chan", t_chan }, { "shm", t_shm },
	{ "file", t_file }, { "blob", t_blob }, { "mem", t_mem }, { "pages", t_pages }, { "carve", t_carve }, { "fault", t_fault }, { "undef", t_undef }, { "window", t_window }, { "fp", t_fp },
	{ "suspend", t_suspend }, { "guard", t_guard },
};

static int __init ifacetest_init(void)
{
	int i;

	fbuf = kmalloc(2048, GFP_KERNEL);
	stack_mem = vzalloc(4 * THREAD_SIZE);
	if (!fbuf || !stack_mem) {
		kfree(fbuf); vfree(stack_mem);
		return -ENOMEM;
	}
	/* (as Linux's stacks and XNU's lie: the exception entry takes a set bit THREAD_SHIFT of sp for an overflow) */
	stack_top = PTR_ALIGN(stack_mem, 2 * THREAD_SIZE) + THREAD_SIZE;
	for (i = 0; i < ARRAY_SIZE(tests); i++)
		if (!strcmp(t, tests[i].name))
			break;
	if (i < ARRAY_SIZE(tests))
		tests[i].fn();
	else
		CHECK(0, "no such test: t=%s", t);
	pr_info("ifacetest: %s: %s\n", t, bad ? "FAIL" : "ok");
	kfree(fbuf); vfree(stack_mem);
	return -EAGAIN;
}
module_init(ifacetest_init);
MODULE_LICENSE("GPL");
