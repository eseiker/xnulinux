// SPDX-License-Identifier: GPL-2.0-only
/*
 * The hosted system's /sbin/launchd for run-xnu.sh: no dyld and no libSystem, Darwin system calls only. It writes to the
 * console, forks, waits for the child and halts, so every line it prints is a step of XNU's user space that worked: exec
 * of a static image, EL0 entry, system calls, a second address space, exit and wait4.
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

static unsigned long len(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }
static void put(long fd, const char *s) { sys(4, fd, (long)s, len(s)); }

void start(void)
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
	put(fd, "EL0HELLO: parent reaped child; halting\n");
	sys(55, 0x8, 0, 0);		/* reboot(RB_HALT): the hosted system ends */
	for (;;) ;
}
