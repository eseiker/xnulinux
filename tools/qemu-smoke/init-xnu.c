// SPDX-License-Identifier: GPL-2.0-only
/*
 * PID 1 of run-xnu.sh's guest. Puts /launchd on the HFS+ partition of /disk.img as sbin/launchd (a loop device at the
 * partition's offset, Linux's hfsplus mounted with force: the volume is journaled), then loads fki.ko and xnu.ko, which
 * boots XNU from that disk and returns when the hosted system ends; then whose the memory is, xnu.ko unloaded.
 * With BALLOON (MiB, the balloon_mb XNU_ARGS has), a second process waits until XNU has lent that much, asks for none and
 * waits until XNU has it all back, while the hosted system runs.
 * With SUSPEND (how many times), a second process suspends Linux that often once the hosted system's user space is up, and
 * waits each time until its kernel has said that it is awake again.
 * With CRASH (names of xnu.ko's crash=), the hosted system is started once for each of them first; a second process writes
 * the name once its user space is up, and when the run has ended this one goes to every CPU of Linux's.
 * Built with PART_OFF and PART_LEN (bytes), FKI_ARGS and XNU_ARGS (module parameters).
 */
#include "sys.h"

struct loop_info64 {
	unsigned long dev, ino, rdev, offset, sizelimit;
	unsigned int number, encrypt_type, encrypt_key_size, flags;
	char file_name[64], crypt_name[64], encrypt_key[32];
	unsigned long init[2];
};
struct loop_config { unsigned int fd, block_size; struct loop_info64 info; unsigned long reserved[8]; };
#define LOOP_CONFIGURE 0x4C0A
#define LOOP_CLR_FD 0x4C01

static char buf[65536];

static long put_launchd(void)
{
	struct loop_config cfg = { 0 };
	long img = sc(SYS_openat, AT_FDCWD, (long)"/disk.img", 2, 0, 0);
	long lo = sc(SYS_openat, AT_FDCWD, (long)"/dev/loop0", 2, 0, 0);
	long in, out, n, total = 0, r;

	if (img < 0 || lo < 0) { report("open /disk.img, /dev/loop0", img < 0 ? img : lo); return -1; }
	cfg.fd = (unsigned int)img;
	cfg.info.offset = PART_OFF;
	cfg.info.sizelimit = PART_LEN;
	if ((r = sc(SYS_ioctl, lo, LOOP_CONFIGURE, (long)&cfg, 0, 0))) { report("LOOP_CONFIGURE", r); return -1; }
	if ((r = sc(SYS_mount, (long)"/dev/loop0", (long)"/mnt", (long)"hfsplus", 0, (long)"force"))) { report("mount hfsplus", r); return -1; }
	sc(SYS_mkdirat, AT_FDCWD, (long)"/mnt/sbin", 0755, 0, 0);
	sc(SYS_mkdirat, AT_FDCWD, (long)"/mnt/dev", 0755, 0, 0);	/* devfs's mount point */
	in = sc(SYS_openat, AT_FDCWD, (long)"/launchd", 0, 0, 0);
	out = sc(SYS_openat, AT_FDCWD, (long)"/mnt/sbin/launchd", 01 | 0100 | 01000, 0755, 0);	/* O_WRONLY|O_CREAT|O_TRUNC */
	while (in >= 0 && out >= 0 && (n = sc(SYS_read, in, (long)buf, sizeof(buf), 0, 0)) > 0)
		total += sc(SYS_write, out, (long)buf, n, 0, 0);
	if (out >= 0) { sc(SYS_fchmod, out, 0755, 0, 0, 0); sc(SYS_close, out, 0, 0, 0, 0); }
	if (in >= 0) sc(SYS_close, in, 0, 0, 0, 0);
	report("launchd bytes on the disk", total);
	if ((r = sc(SYS_umount2, (long)"/mnt", 0, 0, 0, 0))) { report("umount", r); return -1; }
	sc(SYS_ioctl, lo, LOOP_CLR_FD, 0, 0, 0);
	sc(SYS_sync, 0, 0, 0, 0, 0);
	return total > 0 ? 0 : -1;
}

#ifdef BALLOON
#define XNU_PARAM "/sys/module/xnu/parameters/"
static long lent_mb(void)	/* < 0: xnu.ko is not there yet */
{
	char b[24];
	long fd = sc(SYS_openat, AT_FDCWD, (long)XNU_PARAM "balloon_lent_mb", 0, 0, 0), n, v = 0;

	if (fd < 0) return fd;
	n = sc(SYS_read, fd, (long)b, sizeof(b), 0, 0);
	sc(SYS_close, fd, 0, 0, 0, 0);
	for (long i = 0; i < n && b[i] >= '0' && b[i] <= '9'; i++) v = v * 10 + b[i] - '0';
	return v;
}

static long wait_lent(long mb, int seconds)
{
	const long tenth[2] = { 0, 100000000 };

	for (int i = 0; i < seconds * 10 && lent_mb() != mb; i++)
		sc(SYS_nanosleep, (long)tenth, 0, 0, 0, 0);
	return lent_mb();
}

static long balloon(void)	/* (no line of its own: the console is XNU's now) 1: not lent, 2: not back */
{
	long fd;

	if (wait_lent(BALLOON, 600) != BALLOON) return 1;
	fd = sc(SYS_openat, AT_FDCWD, (long)XNU_PARAM "balloon_mb", 1, 0, 0);
	sc(SYS_write, fd, (long)"0", 1, 0, 0);
	sc(SYS_close, fd, 0, 0, 0, 0);
	return wait_lent(0, 60) ? 2 : 0;
}
#endif

#if defined(SUSPEND) || defined(CRASH)
static void wait_log(long fd, const char *what)	/* until a record of the kernel's log has it: XNU's console goes there */
{
	long n, w = len(what);

	for (;;) {
		n = sc(SYS_read, fd, (long)buf, sizeof(buf), 0, 0);	/* one record (< 0: some were overwritten, the next is there) */
		for (long i = 0; i + w <= n; i++) {
			long k = 0;

			while (k < w && buf[i + k] == what[k]) k++;
			if (k == w) return;
		}
	}
}

#endif

#ifdef CRASH
static long every_cpu(void)	/* this process on each of the four: 0, or the error for the first it does not get to */
{
	for (unsigned long c = 0; c < 4; c++) {
		unsigned long mask = 1UL << c;
		long r = sc(SYS_sched_setaffinity, 0, sizeof(mask), (long)&mask, 0, 0);

		if (r) return r;
	}
	unsigned long all = 15;
	return sc(SYS_sched_setaffinity, 0, sizeof(all), (long)&all, 0, 0);
}

static void report_kind(const char *what, const char *kind, long r)
{
	char b[80];
	int n = 0;

	while (*what) b[n++] = *what++;
	while (*kind) b[n++] = *kind++;
	b[n] = 0;
	report(b, r);
}

static void crashes(void)
{
	static const char *const kinds[] = { CRASH 0 };

	for (int i = 0; kinds[i]; i++) {
		long fd = sc(SYS_openat, AT_FDCWD, (long)"/dev/kmsg", 0, 0, 0), pid;
		int status;

		sc(SYS_lseek, fd, 0, 2 /* SEEK_END */, 0, 0);	/* this run's records, not the last one's */
		pid = sc(SYS_clone, 17, 0, 0, 0, 0);
		if (pid == 0) {
			wait_log(fd, "EL0HELLO: child after fork");
			pause_ms(500);
			sc(93, put("/sys/module/xnu/parameters/crash", kinds[i]) < 0, 0, 0, 0, 0);
		}
		report_kind("xnu.ko, to go wrong with ", kinds[i], load("/xnu.ko", XNU_ARGS));
		sc(129, pid, 9, 0, 0, 0);
		sc(SYS_wait4, pid, (long)&status, 0, 0, 0);
		sc(SYS_close, fd, 0, 0, 0, 0);
		pause_ms(300);		/* the kernel's own lines first */
		report_kind("every CPU is Linux's after ", kinds[i], every_cpu());
		report_kind("xnu.ko unloaded after ", kinds[i], unload("xnu"));
	}
}
#endif

#ifdef SUSPEND
static long suspends(void)	/* how many went through before one did not */
{
	long fd = sc(SYS_openat, AT_FDCWD, (long)"/dev/kmsg", 0, 0, 0);
	int n = 0;

	if (fd < 0) return 100;
	wait_log(fd, "EL0HELLO: clocks read");
	while (n < SUSPEND && sleep_once() == 6) {
		wait_log(fd, "linux64: awake again");
		n++;
	}
	return n;
}
#endif

void _start(void)
{
	long r;
#if defined(BALLOON) || defined(SUSPEND)
	long pid;
	int status = -1;
#endif

	init_console();
	sc(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0);
	sc(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0);
	if (put_launchd() == 0) {
		r = load("/fki.ko", FKI_ARGS);
		report("fki.ko", r);
		if (r == 0) {
			show("/sys/module/fki/parameters/lent_mb");
#ifdef CRASH
			crashes();
#endif
#ifdef BALLOON
			pid = sc(SYS_clone, 17 /* SIGCHLD */, 0, 0, 0, 0);
			if (pid == 0)
				sc(93 /* exit */, balloon(), 0, 0, 0, 0);
#endif
#ifdef SUSPEND
			pid = sc(SYS_clone, 17, 0, 0, 0, 0);
			if (pid == 0)
				sc(93, suspends(), 0, 0, 0, 0);
#endif
			report("xnu.ko", load("/xnu.ko", XNU_ARGS));
#ifdef BALLOON
			sc(129 /* kill */, pid, 9, 0, 0, 0);	/* (where the system ended before the balloon had moved) */
			sc(SYS_wait4, pid, (long)&status, 0, 0, 0);
			report("balloon lent and back", status & 0x7f ? -(status & 0x7f) : status >> 8);
			show(XNU_PARAM "balloon_lent_mb");
#endif
#ifdef SUSPEND
			sc(129, pid, 9, 0, 0, 0);	/* (where the system ended first) */
			sc(SYS_wait4, pid, (long)&status, 0, 0, 0);
			report("suspends with XNU running", status & 0x7f ? -(status & 0x7f) : status >> 8);
#endif
			report("xnu.ko unloaded", unload("xnu"));
			show("/sys/module/fki/parameters/lent_mb");
		}
	}
	power_off();
}
