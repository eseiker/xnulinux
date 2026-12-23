// SPDX-License-Identifier: GPL-2.0-only
/*
 * PID 1 of run-iface.sh's guest: fki.ko, then fki-ko/test/iface's module once per group (GROUPS), and fki.ko unloaded;
 * then power off.
 */
#include "sys.h"

void _start(void)
{
	static const char *groups[] = { GROUPS, 0 };
	long r;

	init_console();
	sc(SYS_mkdirat, AT_FDCWD, (long)"/sys", 0755, 0, 0);
	sc(SYS_mount, (long)"sysfs", (long)"/sys", (long)"sysfs", 0, 0);
	r = load("/fki.ko", "");
	report("fki.ko", r);
	for (int i = 0; groups[i] && r == 0; i++)
		report(groups[i], load("/ifacetest.ko", groups[i]));	/* the test module never stays loaded */
	report("fki.ko unloaded", unload("fki"));
	power_off();
}
