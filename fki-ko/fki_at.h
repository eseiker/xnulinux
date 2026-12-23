/* SPDX-License-Identifier: GPL-2.0-only */
/* What fki_pm.c's gate knows of each CPU: for the guard (fki_guard.c) and the exceptions (fki_arm64.c) too. */
#ifndef FKI_AT_H
#define FKI_AT_H

#include <linux/percpu.h>

enum { AT_NONE, AT_FOREIGN, AT_LINUX, AT_QUIET };	/* where a CPU's foreign kernel is; AT_QUIET: it can stay there */
DECLARE_PER_CPU(int, fki_at);
DECLARE_PER_CPU(unsigned long, fki_in);	/* how often it has gone in */
static inline bool fki_foreign_here(void) { return raw_cpu_read(fki_at) == AT_FOREIGN; }

#endif
