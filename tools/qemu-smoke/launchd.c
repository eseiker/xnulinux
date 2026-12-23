// SPDX-License-Identifier: GPL-2.0-only
/*
 * The hosted system's /sbin/launchd for run-xnu.sh: no dyld and no libSystem, Darwin system calls only. It writes to the
 * console, forks, waits for the child and halts, so every line it prints is a step of XNU's user space that worked: exec
 * of a static image, EL0 entry, system calls, a second address space, exit and wait4.
 * With STAY it does not halt: the system stays up for what the host does with it, until the host ends the run.
 * With LINGER it stays that many seconds before it halts, for what the host does with a system that is up. With SPIN too
 * a child keeps a CPU busy meanwhile, and it says how long that was on the wall clock and on mach_absolute_time(), which
 * does not count the host's sleep.
 * Pure PC-relative code (no fixups): mkstatic.py makes the linked image static.
 */
static long sys(long n, long a, long b, long c)
{
	register long x16 __asm__("x16") = n, x0 __asm__("x0") = a, x1 __asm__("x1") = b, x2 __asm__("x2") = c;

	__asm__ volatile("svc #0x80" : "+r"(x0) : "r"(x16), "r"(x1), "r"(x2) : "memory", "cc");
	return x0;
}

static long xfork(long *child)	/* Darwin's fork trap: x0 is the other side's pid, x1 is 1 in the child */
{
	register long x16 __asm__("x16") = 2, x0 __asm__("x0") = 0, x1 __asm__("x1") = 0;

	__asm__ volatile("svc #0x80" : "+r"(x0), "+r"(x1) : "r"(x16) : "memory", "cc");
	*child = x1;
	return x0;
}

#if defined(STAY) || defined(LINGER)
struct wait { long sec; int usec, pad; };
static void stay(struct wait *tv)		/* select(0, NULL, NULL, NULL, tv): NULL is for ever */
{
	register long x16 __asm__("x16") = 93, x0 __asm__("x0") = 0, x1 __asm__("x1") = 0, x2 __asm__("x2") = 0,
		x3 __asm__("x3") = 0, x4 __asm__("x4") = (long)tv;

	__asm__ volatile("svc #0x80" : "+r"(x0), "+r"(x1) : "r"(x16), "r"(x2), "r"(x3), "r"(x4) : "memory", "cc");
}
#endif

static unsigned long len(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }
static void put(long fd, const char *s) { sys(4, fd, (long)s, len(s)); }

#ifdef SPIN
struct times { long wall_ms, awake_ms; };
static struct times now(void)		/* gettimeofday(&tv, NULL, &abs): the hosted clock is 24 MHz whatever the host's is */
{
	struct { long sec; int usec, pad; } tv = { 0, 0, 0 };
	unsigned long abs = 0;

	sys(116, (long)&tv, 0, (long)&abs);
	return (struct times){ tv.sec * 1000 + tv.usec / 1000, (long)(abs / 24000) };
}
static char *digits(char *end, long v) { *--end = 0; do *--end = '0' + v % 10; while (v /= 10); return end; }
#endif

/*
 * The entry: XNU leaves sp at the argument block of a static image (argc, argv, envp, the apple strings), which is 8- or
 * 16-byte aligned by how many pointers that block has, and the C code below needs 16 (an sp-relative access with sp
 * not 16-byte aligned is an SP alignment fault at EL0). dyld's own entry aligns it the same way.
 */
__asm__(".globl _start\n.p2align 2\n_start:\n"
	"\tmov x29, #0\n\tmov x30, #0\n\tmov x9, sp\n\tand sp, x9, #~15\n\tbl _launchd_main\n\tb .\n");

void launchd_main(void)
{
	long fd = sys(5, (long)"/dev/console", 2, 0), child, pid;
	int status = 0;

	put(fd, "EL0HELLO: hello from XNU user space\n");
	put(fd, sys(20, 0, 0, 0) == 1 ? "EL0HELLO: getpid() = 1\n" : "EL0HELLO: getpid() is not 1\n");
	pid = xfork(&child);
	if (child) {
		put(fd, "EL0HELLO: child after fork\n");
		sys(1, 0, 0, 0);
	}
	sys(7, pid, (long)&status, 0);	/* wait4 */
#ifdef STAY
	put(fd, "EL0HELLO: parent reaped child; staying\n");
	for (;;) stay(0);
#endif
#ifdef SPIN
	char b[24], *e = b + sizeof(b);
	struct times t0 = now(), t1;

	put(fd, "EL0HELLO: clocks read\n");	/* a suspend from here on is between the two readings */
	xfork(&child);
	if (child)
		for (;;) sys(20, 0, 0, 0);
#endif
#ifdef LINGER
	stay(&(struct wait){ LINGER, 0, 0 });
#endif
#ifdef SPIN
	t1 = now();
	put(fd, "EL0HELLO: ms awake: ");
	put(fd, digits(e, t1.awake_ms - t0.awake_ms));
	put(fd, "\nEL0HELLO: ms on the wall clock: ");
	put(fd, digits(e, t1.wall_ms - t0.wall_ms));
	put(fd, "\n");
#endif
	put(fd, "EL0HELLO: parent reaped child; halting\n");
	sys(55, 0x8, 0, 0);		/* reboot(RB_HALT): the hosted system ends */
	for (;;) ;
}
