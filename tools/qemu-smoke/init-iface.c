// SPDX-License-Identifier: GPL-2.0-only
/*
 * PID 1 of run-iface.sh's guest: fki.ko, then fki-ko/test/iface's module once per group (GROUPS); then the same with a
 * reservation (RESV_GROUPS), fki.ko unloaded and loaded in between, and at last unloaded with a page of Linux's in it that
 * cannot be moved; then power off. In between the host sleeps (suspend to idle, woken by the clock) with the module's
 * foreign kernel running (t=suspend), with a host call of its unanswered, and is refused where it cannot be stopped.
 */
#include "sys.h"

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

#define GO "/sys/module/ifacetest/parameters/go"
static void wait_running(void)		/* until the module says that its foreign kernel runs */
{
	char c = 0;

	while (c != '2') {
		long fd = sc(SYS_openat, AT_FDCWD, (long)GO, 0, 0, 0);

		if (fd >= 0) {
			sc(SYS_read, fd, (long)&c, 1, 0, 0);
			sc(SYS_close, fd, 0, 0, 0, 0);
		}
		pause_ms(20);
	}
}

/* The module's foreign kernel, and Linux suspended so many times with it; refused: it is told to end after that */
static void suspended(const char *args, int times, int hostcalls, int refused)
{
	long pid, svc = 0;

	if (hostcalls && !(svc = sc(SYS_clone, 17 /* SIGCHLD */, 0, 0, 0, 0)))
		service();
	pid = sc(SYS_clone, 17, 0, 0, 0, 0);
	if (pid == 0) {
		report(args, load("/ifacetest.ko", args));
		sc(93, 0, 0, 0, 0, 0);
	}
	wait_running();
	while (times--)
		report("suspend", sleep_once());
	if (refused)
		put(GO, "0");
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
		suspended("t=suspend want=2", 2, 0, 0);
		suspended("t=suspend want=1 hc=1", 1, 1, 0);
		suspended("t=suspend reg=0", 1, 0, 1);
		suspended("t=suspend hold=1", 1, 0, 1);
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
