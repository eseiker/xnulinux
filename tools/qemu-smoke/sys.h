/* SPDX-License-Identifier: GPL-2.0-only */
/* What the freestanding init programs (init-iface.c, init-xnu.c) need: Linux system calls, console output, finit_module. */
#pragma once

static long sc6(long n, long a, long b, long c, long d, long e, long f)
{
	register long x8 __asm__("x8") = n, x0 __asm__("x0") = a, x1 __asm__("x1") = b, x2 __asm__("x2") = c,
		x3 __asm__("x3") = d, x4 __asm__("x4") = e, x5 __asm__("x5") = f;
	__asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory");
	return x0;
}
static long sc(long n, long a, long b, long c, long d, long e) { return sc6(n, a, b, c, d, e, 0); }

/* the compiler may call these for structure copies and initializers (-nostdlib) */
void *memset(void *d, int c, unsigned long n) { unsigned char *p = d; while (n--) *p++ = (unsigned char)c; return d; }
void *memcpy(void *d, const void *s, unsigned long n) { unsigned char *p = d; const unsigned char *q = s; while (n--) *p++ = *q++; return d; }

#define AT_FDCWD -100
#define SYS_mkdirat 34
#define SYS_umount2 39
#define SYS_mount 40
#define SYS_fchmod 52
#define SYS_openat 56
#define SYS_close 57
#define SYS_lseek 62
#define SYS_read 63
#define SYS_write 64
#define SYS_dup3 24
#define SYS_sync 81
#define SYS_delete_module 106
#define SYS_reboot 142
#define SYS_ioctl 29
#define SYS_finit_module 273
#define SYS_nanosleep 101
#define SYS_sched_setaffinity 122
#define SYS_clone 220
#define SYS_wait4 260
#define SYS_pipe2 59
#define SYS_vmsplice 75
#define SYS_munmap 215
#define SYS_mmap 222

static int len(const char *s) { int n = 0; while (s[n]) n++; return n; }
static void say(const char *s) { sc(SYS_write, 1, (long)s, len(s), 0, 0); }
static char *digits(char *end, long v)	/* v's digits before end: where they begin */
{
	int neg = v < 0;

	if (neg) v = -v;
	do { *--end = '0' + v % 10; v /= 10; } while (v);
	if (neg) *--end = '-';
	return end;
}
/* "INIT: WHAT = r" */
static void report(const char *what, long r)
{
	char line[256], b[24];
	const char *part[] = { "INIT: ", what, " = ", 0 };
	int n = 0;

	for (int i = 0; part[i]; i++)
		for (const char *c = part[i]; *c && n < 230; c++) line[n++] = *c;
	for (char *c = digits(b + 24, r); c < b + 24; c++) line[n++] = *c;
	line[n++] = '\n';
	sc(SYS_write, 1, (long)line, n, 0, 0);
}

static long put(const char *path, const char *s)	/* what the write says */
{
	long fd = sc(SYS_openat, AT_FDCWD, (long)path, 1, 0, 0), r;

	if (fd < 0) return fd;
	r = sc(SYS_write, fd, (long)s, len(s), 0, 0);
	sc(SYS_close, fd, 0, 0, 0, 0);
	return r;
}

/* What is said goes to the kernel's log, a record for each write: its lines and XNU's do not come in the middle of one */
static void init_console(void)
{
	sc(SYS_mount, (long)"devtmpfs", (long)"/dev", (long)"devtmpfs", 0, 0);
	sc(SYS_mount, (long)"proc", (long)"/proc", (long)"proc", 0, 0);
	put("/proc/sys/kernel/printk_devkmsg", "on\n");		/* all of them */
	long fd = sc(SYS_openat, AT_FDCWD, (long)"/dev/kmsg", 1, 0, 0);
	if (fd >= 0) { sc(SYS_dup3, fd, 1, 0, 0, 0); sc(SYS_dup3, fd, 2, 0, 0, 0); }
}

static long load(const char *path, const char *args)
{
	long fd = sc(SYS_openat, AT_FDCWD, (long)path, 0, 0, 0), r;

	if (fd < 0) return fd;
	r = sc(SYS_finit_module, fd, (long)args, 0, 0, 0);
	sc(SYS_close, fd, 0, 0, 0, 0);
	return r;
}

/* "INIT: PATH = what it holds" (sysfs: a line) */
static __attribute__((unused)) void show(const char *path)
{
	char b[128];
	long fd = sc(SYS_openat, AT_FDCWD, (long)path, 0, 0, 0), n;

	if (fd < 0) { report(path, fd); return; }
	const char *part[] = { "INIT: ", path, " = ", 0 };
	int at = 0;
	for (int i = 0; part[i]; i++)
		for (const char *c = part[i]; *c && at < 96; c++) b[at++] = *c;
	n = sc(SYS_read, fd, (long)(b + at), sizeof(b) - at, 0, 0);
	sc(SYS_write, 1, (long)b, at + (n > 0 ? n : 0), 0, 0);
	sc(SYS_close, fd, 0, 0, 0, 0);
}

static __attribute__((unused)) long unload(const char *name) { return sc(SYS_delete_module, (long)name, 0, 0, 0, 0); }

static __attribute__((unused)) void pause_ms(long ms)
{
	const long t[2] = { ms / 1000, ms % 1000 * 1000000 };

	sc(SYS_nanosleep, (long)t, 0, 0, 0, 0);
}

/* Linux suspended to idle until its clock wakes it 4 s later: what the write to /sys/power/state says (6: it has slept) */
static __attribute__((unused)) long sleep_once(void)
{
	long r;

	put("/sys/class/rtc/rtc0/wakealarm", "0");
	put("/sys/class/rtc/rtc0/wakealarm", "+4");
	r = put("/sys/power/state", "freeze");
	pause_ms(300);		/* the kernel's own lines first: the console is one */
	return r;
}

static void __attribute__((noreturn)) power_off(void)
{
	say("INIT: done\n");
	sc(SYS_sync, 0, 0, 0, 0, 0);
	sc(SYS_reboot, 0xfee1dead, 0x28121969, 0x4321fedc, 0, 0);
	for (;;) ;
}
