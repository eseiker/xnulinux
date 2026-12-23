/* SPDX-License-Identifier: GPL-2.0-only */
/* Shared between fki's own files (not part of the interface in fki.h). */
#ifndef FKI_INTERNAL_H
#define FKI_INTERNAL_H

/* Run fn(arg) where Linux may run it (a Linux-compliant stack), keeping the caller's exception mask. */
void fki_linux_runs_ext(void (*fn)(void *), void *arg);

/* Architecture backend hooks (fki_arm64.c). */
int fki_arch_init(void);
void fki_arch_exit(void);
void fki_arch_linux_runs(void (*fn)(void *), void *arg);
void fki_fpsimd_forget(void);

/* The page of a foreign kernel's memory at pa (fki_mem_open), with a reference; NULL for any other address, Linux's own included. */
struct page *fki_foreign_page(unsigned long pa);
int fki_foreign_held(unsigned long pa);

/* The gate that is shut over a system suspend (fki_pm.c) */
int fki_pm_init(void);
void fki_pm_exit(void);
void fki_gate_in(void);
void fki_gate_out(void);
void fki_gate_left(void);
void fki_gate_quiet(bool quiet);
bool fki_gate_pause(void);

/* A foreign kernel that does not give its CPUs back (fki_guard.c) */
void fki_guard_poll(void);
unsigned long fki_guard_out(void);

int fki_cpu_map(int cpu);
void fki_kick_linux_cpu(int cpu);	/* fki_kick_cpu, by Linux's number of the CPU */
int fki_hostcall_init(void);
void fki_hostcall_exit(void);
int fki_chan_init(void);
void fki_chan_exit(void);
int fki_shm_init(void);
void fki_shm_exit(void);
/* Raise host events (fki.h: FKI_EVENT_*), from any Linux context. */
void fki_event_raise(unsigned int events);
#endif
