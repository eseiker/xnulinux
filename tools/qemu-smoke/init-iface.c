// SPDX-License-Identifier: GPL-2.0-only
/*
 * PID 1 of run-iface.sh's guest: fki.ko, then fki-ko/test/iface's module once per group (GROUPS); then the same with a
 * reservation (RESV_GROUPS), fki.ko unloaded and loaded in between, and at last unloaded with a page of Linux's in it that
 * cannot be moved; then power off. In between the host sleeps (suspend to idle, woken by the clock) with the module's
 * foreign kernel running (t=suspend), with a host call of its unanswered, and is refused where it cannot be stopped.
 */
#include "sys.h"

static long put(const char *path, const char *s)	/* what the write says */
{
	long fd = sc(SYS_openat, AT_FDCWD, (long)path, 1, 0, 0), r;

	if (fd < 0) return fd;
	r = sc(SYS_write, fd, (long)s, len(s), 0, 0);
	sc(SYS_close, fd, 0, 0, 0, 0);
	return r;
}

static void pause_ms(long ms)
{
	const long t[2] = { ms / 1000, ms % 1000 * 1000000 };

	sc(SYS_nanosleep, (long)t, 0, 0, 0, 0);
}

/* A host service that takes a second and a half for each request */
static void service(void)
{
	char b[64];
	long fd = sc(SYS_openat, AT_FDCWD, (long)"/dev/xnu-hostcall", 2, 0, 0), n;

	while (fd >= 0 && (n = sc(SYS_read, fd, (long)b, sizeof(b), 0, 0)) >= 8) {
		pause_ms(1500);
		sc(SYS_write, fd, (long)b, n, 0, 0);
	}
	sc(93 /* exit */, 1, 0, 0, 0, 0);
}

static long sleep_once(void)		/* for 4 s: what the write to /sys/power/state says (6: the host has slept) */
{
	long r;

	put("/sys/class/rtc/rtc0/wakealarm", "0");
	put("/sys/class/rtc/rtc0/wakealarm", "+4");
	r = put("/sys/power/state", "freeze");
	pause_ms(300);		/* the kernel's own lines first: the console is one */
	return r;
}

static void suspended(const char *args, int times, int hostcalls)
{
	long pid, svc = 0;

	if (hostcalls && !(svc = sc(SYS_clone, 17 /* SIGCHLD */, 0, 0, 0, 0)))
		service();
	pid = sc(SYS_clone, 17, 0, 0, 0, 0);
	if (pid == 0) {
		report(args, load("/ifacetest.ko", args));
		sc(93, 0, 0, 0, 0, 0);
	}
	while (times--) {
		pause_ms(1500);
		report("suspend", sleep_once());
	}
	sc(SYS_wait4, pid, 0, 0, 0, 0);
	if (svc > 0) {
		sc(129 /* kill */, svc, 9, 0, 0, 0);
		sc(SYS_wait4, svc, 0, 0, 0, 0);
	}
}

void _start(void)
{
	static const char *groups[] = { GROUPS, 0 }, *resv_groups[] = { RESV_GROUPS, 0 };
	long r;

	init_console();
	sc(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0);
	sc(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0);
	r = load("/fki.ko", "");
	report("fki.ko", r);
	for (int i = 0; groups[i] && r == 0; i++)
		report(groups[i], load("/ifacetest.ko", groups[i]));	/* the test module never stays loaded */
	if (r == 0) {
		report("suspend with no foreign kernel", sleep_once());
		suspended("t=suspend want=2", 2, 0);
		suspended("t=suspend want=1 hc=1", 1, 1);
		suspended("t=suspend reg=0 secs=4", 1, 0);
		suspended("t=suspend hold=5000 secs=9", 1, 0);
	}
	for (int i = 0; resv_groups[i] && r == 0; i++) {
		report("fki.ko unloaded", unload("fki"));
		r = load("/fki.ko", RESV);
		report("fki.ko " RESV, r);
		if (r == 0)
			report(resv_groups[i], load("/ifacetest.ko", resv_groups[i]));
	}
	report("fki.ko unloaded at last", unload("fki"));
	power_off();
}
