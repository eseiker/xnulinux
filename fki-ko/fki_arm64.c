// SPDX-License-Identifier: GPL-2.0-only
/*
 * Foreign kernel interface, version 1: native arm64 (EL1) backend.
 */
#include "fki.h"
#include "fki_internal.h"
#include "fki_at.h"
#include <linux/efi.h>
#include <linux/gfp.h>
#include <linux/hardirq.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/irqflags.h>
#include <linux/kprobes.h>
#include <linux/list.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/panic.h>
#include <linux/percpu.h>
#include <linux/pgtable.h>
#include <linux/preempt.h>
#include <linux/printk.h>
#include <linux/sched.h>
#include <linux/sizes.h>
#include <linux/smp.h>
#include <linux/uaccess.h>
#include <linux/delay.h>
#include <linux/highmem.h>
#include <linux/memremap.h>
#include <linux/mutex.h>
#include <linux/vmalloc.h>
#include <asm/arch_timer.h>
#include <asm/barrier.h>
#include <asm/cpufeature.h>
#include <asm/daifflags.h>
#include <asm/neon.h>
#include <asm/pgtable-hwdef.h>
#include <asm/simd.h>
#include <asm/stacktrace.h>
#include <asm/sysreg.h>
#include <asm/tlbflush.h>
#include <asm/virt.h>

unsigned long fki_caps(void)
{
	unsigned long caps = FKI_CAP_EXEC_ONLY;

	if (system_supports_address_auth())
		caps |= FKI_CAP_PAC;
	return caps;
}
EXPORT_SYMBOL(fki_caps);

int fki_cpu_id(void)
{
	return smp_processor_id();
}
EXPORT_SYMBOL(fki_cpu_id);

/*
 * Out-of-tree form only: stock kernels do not export set_memory_x(). The in-tree FKI
 * patch calls it directly; here it is found once through kallsyms (via a kprobe).
 */
typedef int (*set_memory_fn)(unsigned long addr, int numpages);
typedef struct page *(*alloc_contig_fn)(unsigned long nr_pages, gfp_t gfp, int nid, nodemask_t *nodemask);
typedef void (*free_contig_fn)(unsigned long pfn, unsigned long nr_pages);
typedef int (*pud_alloc_fn)(struct mm_struct *mm, p4d_t *p4d, unsigned long address);
static alloc_contig_fn p_alloc_contig;
static free_contig_fn p_free_contig;
/* alloc_contig_range(): its third argument is acr_flags_t from 6.17 (ACR_FLAGS_NONE), a migrate type before */
static int (*p_alloc_contig_range)(unsigned long start, unsigned long end, unsigned int how, gfp_t gfp);
static set_memory_fn p_set_memory_x, p_set_memory_nx;
static unsigned long p_stext, p_end;
static u64 *p_kimage_voffset;
static struct mm_struct *p_init_mm;
static pgd_t *p_swapper_pg_dir;
static pud_alloc_fn p_pud_alloc;
static void (*p_set_swapper_pgd)(pgd_t *pgdp, pgd_t pgd);	/* writes swapper_pg_dir, read-only, through the fixmap */
static void (*p_ct_nmi_exit)(void);	/* fki_lost_leave */
static struct nmi_ctx __percpu *p_nmi_contexts;
static atomic_t *p_panic_cpu;
static int (*p_efi_mem_type)(unsigned long);	/* the firmware's memory map: is the carve-out RAM at all */

static int fki_resolve(void)
{
	static unsigned long (*lookup)(const char *);
	struct kprobe kp = { .symbol_name = "kallsyms_lookup_name" };

	if (p_set_memory_x)
		return 0;
	if (!lookup) {
		if (register_kprobe(&kp))
			return -ENOENT;
		lookup = (void *)kp.addr;
		unregister_kprobe(&kp);
	}
	p_set_memory_x = (set_memory_fn)lookup("set_memory_x");
	p_alloc_contig = (alloc_contig_fn)lookup("alloc_contig_pages_noprof");
	if (!p_alloc_contig)
		p_alloc_contig = (alloc_contig_fn)lookup("alloc_contig_pages");
	p_free_contig = (free_contig_fn)lookup("free_contig_range");
	p_alloc_contig_range = (void *)lookup("alloc_contig_range_noprof");
	if (!p_alloc_contig_range)
		p_alloc_contig_range = (void *)lookup("alloc_contig_range");
	p_set_memory_nx = (set_memory_fn)lookup("set_memory_nx");
	p_stext = lookup("_stext");
	p_end = lookup("_end");
	p_kimage_voffset = (u64 *)lookup("kimage_voffset");
	p_init_mm = (struct mm_struct *)lookup("init_mm");
	p_swapper_pg_dir = (pgd_t *)lookup("swapper_pg_dir");
	p_pud_alloc = (pud_alloc_fn)lookup("__pud_alloc");
	p_set_swapper_pgd = (void *)lookup("set_swapper_pgd");
	p_efi_mem_type = (void *)lookup("efi_mem_type");
	p_ct_nmi_exit = (void *)lookup("ct_nmi_exit");
	p_nmi_contexts = (void __percpu *)lookup("nmi_contexts");
	p_panic_cpu = (void *)lookup("panic_cpu");
	return p_set_memory_x && p_set_memory_nx ? 0 : -ENOENT;
}

int fki_region_alloc(unsigned long size, struct fki_region *r)
{
	unsigned long n = PAGE_ALIGN(size) >> PAGE_SHIFT;
	void *va;
	int err;

	/* vmap() memory is never executable on current kernels; vmalloc + set_memory_x is (out-of-tree form). */
	err = fki_resolve();
	if (err)
		return err;
	va = vzalloc(n << PAGE_SHIFT);
	if (!va)
		return -ENOMEM;
	err = p_set_memory_x((unsigned long)va, n);
	if (err) {
		vfree(va);
		return err;
	}
	r->va = va;
	r->pa = page_to_phys(vmalloc_to_page(va));
	r->size = n << PAGE_SHIFT;
	r->handle = NULL;
	return 0;
}
EXPORT_SYMBOL(fki_region_alloc);

void fki_region_free(struct fki_region *r)
{
	p_set_memory_nx((unsigned long)r->va, r->size >> PAGE_SHIFT);
	vfree(r->va);
}
EXPORT_SYMBOL(fki_region_free);

#define FKI_SCTLR_EN (SCTLR_ELx_ENIA | SCTLR_ELx_ENIB | SCTLR_ELx_ENDA | SCTLR_ELx_ENDB)

static __always_inline void keys_read(struct fki_pac_keys *k)
{
	k->ia[0] = read_sysreg_s(SYS_APIAKEYLO_EL1); k->ia[1] = read_sysreg_s(SYS_APIAKEYHI_EL1);
	k->ib[0] = read_sysreg_s(SYS_APIBKEYLO_EL1); k->ib[1] = read_sysreg_s(SYS_APIBKEYHI_EL1);
	k->da[0] = read_sysreg_s(SYS_APDAKEYLO_EL1); k->da[1] = read_sysreg_s(SYS_APDAKEYHI_EL1);
	k->db[0] = read_sysreg_s(SYS_APDBKEYLO_EL1); k->db[1] = read_sysreg_s(SYS_APDBKEYHI_EL1);
	k->ga[0] = read_sysreg_s(SYS_APGAKEYLO_EL1); k->ga[1] = read_sysreg_s(SYS_APGAKEYHI_EL1);
	k->sctlr_en = read_sysreg(sctlr_el1) & FKI_SCTLR_EN;
}

static __always_inline void keys_write(const struct fki_pac_keys *k)
{
	write_sysreg_s(k->ia[0], SYS_APIAKEYLO_EL1); write_sysreg_s(k->ia[1], SYS_APIAKEYHI_EL1);
	write_sysreg_s(k->ib[0], SYS_APIBKEYLO_EL1); write_sysreg_s(k->ib[1], SYS_APIBKEYHI_EL1);
	write_sysreg_s(k->da[0], SYS_APDAKEYLO_EL1); write_sysreg_s(k->da[1], SYS_APDAKEYHI_EL1);
	write_sysreg_s(k->db[0], SYS_APDBKEYLO_EL1); write_sysreg_s(k->db[1], SYS_APDBKEYHI_EL1);
	write_sysreg_s(k->ga[0], SYS_APGAKEYLO_EL1); write_sysreg_s(k->ga[1], SYS_APGAKEYHI_EL1);
	sysreg_clear_set(sctlr_el1, FKI_SCTLR_EN, k->sctlr_en & FKI_SCTLR_EN);
	isb();
}

void fki_fpsimd_forget(void)
{
#ifdef scoped_ksimd	/* 6.19 on: kernel_neon_begin() takes the caller's buffer (the change that brought scoped_ksimd()) */
	struct user_fpsimd_state scratch;	/* where Linux would save a kernel-mode state over a context switch: none here */

	kernel_neon_begin(&scratch);
	kernel_neon_end(&scratch);
#else
	kernel_neon_begin();
	kernel_neon_end();
#endif
}

__attribute__((target("branch-protection=none"))) unsigned long fki_enter(const struct fki_pac_keys *foreign, struct fki_pac_keys *saved)
{
	unsigned long flags;

	fki_fpsimd_forget();
	preempt_disable();
	local_irq_save(flags);
	fki_gate_in();
	keys_read(saved);
	keys_write(foreign);
	return flags;
}
EXPORT_SYMBOL(fki_enter);

__attribute__((target("branch-protection=none"))) void fki_leave(unsigned long cookie, const struct fki_pac_keys *saved)
{
	keys_write(saved);
	fki_gate_left();
	local_irq_restore(cookie);
	preempt_enable();
}
EXPORT_SYMBOL(fki_leave);

__attribute__((target("branch-protection=none"))) int fki_pac_swap(const struct fki_pac_keys *load, struct fki_pac_keys *save)
{
	keys_read(save);
	keys_write(load);
	return 0;
}
EXPORT_SYMBOL(fki_pac_swap);

fki_u64 fki_counter_frequency(void)
{
	return arch_timer_get_cntfrq();
}
EXPORT_SYMBOL(fki_counter_frequency);

fki_u64 fki_counter(void)
{
	return __arch_counter_get_cntvct();
}
EXPORT_SYMBOL(fki_counter);

/* ---- foreign kernel faults ---- */

static unsigned long fki_fault_lo, fki_fault_hi;
static int (*fki_fault_handler)(unsigned long far, unsigned long esr, void *regs);

static int fki_fault_pre(struct kprobe *p, struct pt_regs *kregs)
{
	unsigned long far = kregs->regs[0], esr = kregs->regs[1];
	struct pt_regs *regs = (struct pt_regs *)kregs->regs[2];
	int (*h)(unsigned long, unsigned long, void *) = READ_ONCE(fki_fault_handler);

	if (!h || user_mode(regs))
		return 0;
	/* (a CPU in the foreign kernel: whatever address it was, a wild one as well) */
	if (!fki_foreign_here() && (far < fki_fault_lo || far >= fki_fault_hi) &&
	    (instruction_pointer(regs) < fki_fault_lo || instruction_pointer(regs) >= fki_fault_hi))
		return 0;
	if (h(far, esr, regs))
		return 0;
	instruction_pointer_set(kregs, kregs->regs[30]);	/* __do_kernel_fault returns at once */
	return 1;
}
NOKPROBE_SYMBOL(fki_fault_pre);

unsigned long fki_regs_pc(void *regs) { return instruction_pointer((struct pt_regs *)regs); }
EXPORT_SYMBOL(fki_regs_pc);
unsigned long fki_regs_lr(void *regs) { return ((struct pt_regs *)regs)->regs[30]; }
EXPORT_SYMBOL(fki_regs_lr);
unsigned long fki_regs_pstate(void *regs) { return ((struct pt_regs *)regs)->pstate; }
EXPORT_SYMBOL(fki_regs_pstate);
void fki_regs_set_pc(void *regs, unsigned long pc) { instruction_pointer_set((struct pt_regs *)regs, pc); }
EXPORT_SYMBOL(fki_regs_set_pc);
void fki_regs_set_reg(void *regs, unsigned int n, unsigned long v) { if (n < 31) ((struct pt_regs *)regs)->regs[n] = v; }
EXPORT_SYMBOL(fki_regs_set_reg);
unsigned long fki_regs_reg(void *regs, unsigned int n) { return n < 31 ? ((struct pt_regs *)regs)->regs[n] : 0; }
EXPORT_SYMBOL(fki_regs_reg);

static struct kprobe fki_fault_kp = { .symbol_name = "__do_kernel_fault", .pre_handler = fki_fault_pre };
static int fki_fault_registered;

static int fki_die_pre(struct kprobe *p, struct pt_regs *kregs)
{
	struct pt_regs *regs = (struct pt_regs *)kregs->regs[1];
	unsigned long esr = kregs->regs[2];
	int (*h)(unsigned long, unsigned long, void *) = READ_ONCE(fki_fault_handler);

	if (!h || !regs || user_mode(regs))
		return 0;
	if (!fki_foreign_here() && (instruction_pointer(regs) < fki_fault_lo || instruction_pointer(regs) >= fki_fault_hi))
		return 0;
	if (h(0, esr, regs))
		return 0;
	instruction_pointer_set(kregs, kregs->regs[30]);	/* die returns at once */
	return 1;
}
NOKPROBE_SYMBOL(fki_die_pre);

/*
 * The exceptions Linux only knows to panic over: one its entry code finds no stack for (the foreign kernel's stack has
 * run out, or its stack pointer is not one: panic_bad_stack), and one it has no handler for (panic, from
 * __panic_unhandled). Taken from the foreign kernel's own code they are no failure of Linux's: the CPU leaves the foreign
 * kernel (fki_guard_out). Nothing returns from either function, so it leaves from here, on whatever stack this is, with
 * what the exception's entry counted taken back.
 */
static DEFINE_PER_CPU(unsigned long, fki_lost_to);

static void __noreturn fki_lost_leave(void)
{
	unsigned long to = __this_cpu_read(fki_lost_to);

	if (p_ct_nmi_exit)
		p_ct_nmi_exit();	/* both entries tell RCU so, before 6.x's as an exception, then as an NMI */
	if (in_nmi()) {		/* __nmi_exit(), whose per-CPU count is not exported (TGE was set before the exception, and is) */
		__preempt_count_sub(NMI_OFFSET + HARDIRQ_OFFSET);
		if (is_kernel_in_hyp_mode() && p_nmi_contexts)
			this_cpu_ptr(p_nmi_contexts)->cnt--;
		lockdep_on();
	}
	asm volatile("mov x16, %0; br x16" : : "r" (to) : "x16");	/* (x16: the target's bti c takes it) */
	unreachable();
}
NOKPROBE_SYMBOL(fki_lost_leave);

static int fki_lost(struct pt_regs *kregs, const struct pt_regs *regs, unsigned long esr, unsigned long far)
{
	unsigned long to = fki_guard_out();

	if (!to)
		return 0;
	if (regs)
		pr_alert("fki: the foreign kernel has no stack for an exception on CPU %d: pc %#llx sp %#llx far %#lx esr %#lx\n",
			 smp_processor_id(), regs->pc, regs->sp, far, esr);
	else
		pr_alert("fki: that exception (above) was the foreign kernel's, on CPU %d\n", smp_processor_id());
	__this_cpu_write(fki_lost_to, to);
	instruction_pointer_set(kregs, (unsigned long)fki_lost_leave);
	return 1;
}
NOKPROBE_SYMBOL(fki_lost);

static int fki_bad_stack_pre(struct kprobe *p, struct pt_regs *kregs)
{
	return fki_lost(kregs, (struct pt_regs *)kregs->regs[0], kregs->regs[1], kregs->regs[2]);
}
NOKPROBE_SYMBOL(fki_bad_stack_pre);

static int fki_panic_pre(struct kprobe *p, struct pt_regs *kregs)
{
	/* (nmi_panic has taken panic_cpu before it calls panic: that is an SError or worse, and the machine's) */
	if (!in_nmi() || !p_panic_cpu || atomic_read(p_panic_cpu) != PANIC_CPU_INVALID)
		return 0;
	return fki_lost(kregs, NULL, 0, 0);
}
NOKPROBE_SYMBOL(fki_panic_pre);

static struct kprobe fki_lost_kp[2];
static bool fki_lost_registered[2];

static void fki_lost_probe(void)
{
	static const struct { const char *name; kprobe_pre_handler_t pre; } probe[2] = {
		{ "panic_bad_stack", fki_bad_stack_pre }, { "panic", fki_panic_pre },
	};
	int i;

	for (i = 0; i < 2; i++) {
		memset(&fki_lost_kp[i], 0, sizeof(fki_lost_kp[i]));
		fki_lost_kp[i].symbol_name = probe[i].name;
		fki_lost_kp[i].pre_handler = probe[i].pre;
		fki_lost_registered[i] = register_kprobe(&fki_lost_kp[i]) == 0;
		if (!fki_lost_registered[i])
			pr_warn("fki: no probe of %s(): a foreign kernel that ends there takes Linux with it\n", probe[i].name);
	}
}

static void fki_lost_unprobe(void)
{
	int i;

	for (i = 0; i < 2; i++)
		if (fki_lost_registered[i])
			unregister_kprobe(&fki_lost_kp[i]);
}

static struct kprobe fki_die_kp = { .symbol_name = "die", .pre_handler = fki_die_pre };
static int fki_die_registered;

int fki_fault_register(unsigned long lo, unsigned long hi, int (*handler)(unsigned long far, unsigned long esr, void *regs))
{
	int err;

	if (fki_fault_registered)
		return -EBUSY;
	fki_resolve();		/* (what is not there: fki_lost_leave and fki_panic_pre do without) */
	fki_fault_lo = lo;
	fki_fault_hi = hi;
	WRITE_ONCE(fki_fault_handler, handler);
	err = register_kprobe(&fki_fault_kp);
	if (err) {
		WRITE_ONCE(fki_fault_handler, NULL);
		return err;
	}
	fki_fault_registered = 1;
	fki_die_registered = register_kprobe(&fki_die_kp) == 0;	/* best effort */
	if (!fki_die_registered)
		pr_warn("fki: no die() probe: foreign non-abort exceptions oops\n");
	fki_lost_probe();
	return 0;
}
EXPORT_SYMBOL(fki_fault_register);

void fki_fault_unregister(void)
{
	if (!fki_fault_registered)
		return;
	unregister_kprobe(&fki_fault_kp);
	fki_lost_unprobe();
	if (fki_die_registered) {
		unregister_kprobe(&fki_die_kp);
		fki_die_registered = 0;
		memset(&fki_die_kp, 0, sizeof(fki_die_kp));
		fki_die_kp.symbol_name = "die";
		fki_die_kp.pre_handler = fki_die_pre;
	}
	WRITE_ONCE(fki_fault_handler, NULL);
	fki_fault_registered = 0;
	memset(&fki_fault_kp, 0, sizeof(fki_fault_kp));
	fki_fault_kp.symbol_name = "__do_kernel_fault";
	fki_fault_kp.pre_handler = fki_fault_pre;
}
EXPORT_SYMBOL(fki_fault_unregister);

fki_u64 fki_phys_peek(fki_u64 pa)
{
	if (!pfn_valid(PHYS_PFN(pa)))
		return ~0ULL;
	return READ_ONCE(*(u64 *)phys_to_virt(pa & ~7ULL));
}
EXPORT_SYMBOL(fki_phys_peek);

/* ---- a foreign kernel's memory and the top foreign window ---- */

static unsigned long carve_base, carve_mb;
module_param(carve_base, ulong, 0444);
module_param(carve_mb, ulong, 0444);
/*
 * A foreign kernel's memory (fki_mem_open): a range of physical addresses, and which of its pages are the foreign
 * kernel's now. fki takes those out of Linux's hands with alloc_contig_range(), as virtio-mem does, so each has its one
 * reference, and gives them back with free_contig_range(). The others are Linux's like any page of its memory: fki
 * keeps nothing of them but their absence from the map. The carve-out is a range too, all of it the foreign kernel's.
 * The list and the maps change under fki_mem_lock and fki_mems_lock both, and are read under either.
 */
struct fki_mem {
	struct list_head list;
	unsigned long first, n;		/* the range: its first page frame, and pages */
	unsigned long *held;		/* a bit for each page that is the foreign kernel's; NULL: the carve-out */
	unsigned long held_n;
};
static LIST_HEAD(fki_mems);
static DEFINE_SPINLOCK(fki_mems_lock);
static DEFINE_MUTEX(fki_mem_lock);

/* To read: MiB of Linux's memory that foreign kernels have now */
static int fki_held_get(char *buf, const struct kernel_param *kp)
{
	unsigned long n = 0;
	struct fki_mem *m;

	spin_lock(&fki_mems_lock);
	list_for_each_entry(m, &fki_mems, list)
		n += m->held_n;
	spin_unlock(&fki_mems_lock);
	return sysfs_emit(buf, "%lu\n", n >> (20 - PAGE_SHIFT));
}
static const struct kernel_param_ops fki_held_ops = { .get = fki_held_get };
module_param_cb(held_mb, &fki_held_ops, NULL, 0444);

static int fki_carve_check(unsigned long base, unsigned long len)
{
	unsigned long end = base + len;

	if (end < base) {
		pr_err("fki: carve-out [%#lx, %#lx) overflows physical address space\n", base, end);
		return -EINVAL;
	}
	/* (-ENOTSUPP: there is no firmware map to ask. An address the map does not have is no memory at all.) */
	if (p_efi_mem_type && p_efi_mem_type(base) != -ENOTSUPP) {
		unsigned long a;

		for (a = base; a < end; a += SZ_2M) {
			int t = p_efi_mem_type(a);

			if (t != EFI_LOADER_CODE && t != EFI_LOADER_DATA && t != EFI_BOOT_SERVICES_CODE &&
			    t != EFI_BOOT_SERVICES_DATA && t != EFI_CONVENTIONAL_MEMORY) {
				pr_err("fki: carve-out [%#lx, %#lx) is not all RAM (EFI type %d at %#lx); refusing to map (check carve_base, carve_mb and the VM's memory size)\n",
				       base, end, t, a);
				return -EINVAL;
			}
		}
	}
	if (p_stext && p_end && p_kimage_voffset) {
		unsigned long k_start = p_stext - *p_kimage_voffset;
		unsigned long k_end = p_end - *p_kimage_voffset;

		if (base < k_end && k_start < end) {
			pr_err("fki: carve-out [%#lx, %#lx) overlaps Linux kernel image [%#lx, %#lx); refusing to map (boot with nokaslr or adjust carve_base)\n",
			       base, end, k_start, k_end);
			return -EBUSY;
		}
	}
	if (region_intersects(base, len, IORESOURCE_SYSTEM_RAM, IORES_DESC_NONE) != REGION_DISJOINT) {
		pr_err("fki: carve-out [%#lx, %#lx) overlaps IORESOURCE_SYSTEM_RAM; refusing to map (check mem= and carve_base)\n",
		       base, end);
		return -EBUSY;
	}
	if (region_intersects(base, len, IORESOURCE_MEM, IORES_DESC_NONE) != REGION_DISJOINT) {
		pr_err("fki: carve-out [%#lx, %#lx) overlaps busy/reserved IORESOURCE_MEM; refusing to map (check /proc/iomem and carve_base)\n",
		       base, end);
		return -EBUSY;
	}
	return 0;
}

/* The carve-out with struct pages, kept until fki goes: a driver may still hold pages of an earlier run. */
static struct dev_pagemap carve_pgmap;
static void *carve_va;

/* Whether pa is a page some foreign kernel has now; under fki_mems_lock. */
static bool fki_foreign_live(unsigned long pa)
{
	unsigned long pfn = PHYS_PFN(pa);
	struct fki_mem *m;

	if (pa & ~PAGE_MASK)
		return false;
	list_for_each_entry(m, &fki_mems, list)
		if (pfn >= m->first && pfn - m->first < m->n && (!m->held || test_bit(pfn - m->first, m->held)))
			return true;
	return false;
}

/* The foreign kernel's page at pa, with a reference; NULL for an address outside the memory one has now. */
struct page *fki_foreign_page(unsigned long pa)
{
	struct page *pg = NULL;

	spin_lock(&fki_mems_lock);
	if (fki_foreign_live(pa)) {
		pg = pfn_to_page(PHYS_PFN(pa));
		get_page(pg);
	}
	spin_unlock(&fki_mems_lock);
	return pg;
}

/* Whether the host holds the foreign kernel's page at pa (a mapping, a file, a driver's pin); -EFAULT as above. */
int fki_foreign_held(unsigned long pa)
{
	int held = -EFAULT;

	spin_lock(&fki_mems_lock);
	if (fki_foreign_live(pa))
		held = page_count(pfn_to_page(PHYS_PFN(pa))) > 1;
	spin_unlock(&fki_mems_lock);
	return held;
}

/* How many of the pages from pfn to end the host holds. */
static unsigned long fki_pages_held(unsigned long pfn, unsigned long end)
{
	unsigned long n = 0;

	for (; pfn <= end; pfn++)
		n += page_count(pfn_to_page(pfn)) > 1;
	return n;
}

static void *fki_carve_map(void)
{
	void *va;

	if (carve_va)
		return carve_va;
	if (fki_carve_check(carve_base, carve_mb << 20))
		return NULL;
	carve_pgmap.type = MEMORY_DEVICE_GENERIC;
	carve_pgmap.range.start = carve_base;
	carve_pgmap.range.end = carve_base + ALIGN_DOWN(carve_mb << 20, SZ_2M) - 1;
	carve_pgmap.nr_range = 1;
	va = memremap_pages(&carve_pgmap, numa_node_id());
	if (IS_ERR(va)) {
		pr_warn("fki: no pages for the carve-out at %#lx (%ld)\n", carve_base, PTR_ERR(va));
		return NULL;
	}
	carve_va = va;
	return va;
}

/*
 * Pages of Linux's, and back: n of them from the frame pfn on, all of one zone. Taking them moves out what Linux has there,
 * which can sleep and take long; -EBUSY says it could not be moved now. They come cleared, as Linux's data is not the
 * foreign kernel's to read.
 */
#ifdef ACR_FLAGS_NONE
#define FKI_CONTIG_HOW (__force unsigned int)ACR_FLAGS_NONE
#else
#define FKI_CONTIG_HOW MIGRATE_MOVABLE
#endif
static int fki_pages_take(unsigned long pfn, unsigned long n)
{
	unsigned long i;

	if (p_alloc_contig_range(pfn, pfn + n, FKI_CONTIG_HOW, GFP_KERNEL | __GFP_NOWARN))
		return -EBUSY;
	for (i = 0; i < n; i++)
		clear_highpage(pfn_to_page(pfn + i));
	return 0;
}

/* The zone of the n pages from pfn on, where all of them are memory Linux has mapped, of one zone; else NULL. */
static struct zone *fki_pages_zone(unsigned long pfn, unsigned long n)
{
	struct page *pg = pfn_to_online_page(pfn);
	struct zone *zone = pg ? page_zone(pg) : NULL;
	unsigned long i;

	/* (a frame with no memory, or memory the firmware keeps from Linux, is reserved; so is the kernel's own image) */
	for (i = 0; zone && i < n; i++) {
		pg = pfn_to_page(pfn + i);
		if (page_zone(pg) != zone || (PageReserved(pg) && !pfn_is_map_memory(pfn + i)))
			zone = NULL;
	}
	return zone;
}

/*
 * Where a foreign kernel's memory is looked for: the longest stretch of Linux's memory in one zone, in ZONE_MOVABLE where
 * there is one (movablecore= on the command line), which has only pages Linux can move. The foreign kernel maps all of
 * its range, so there is nothing in it that Linux does not map itself: a device's memory, or the firmware's.
 */
static void fki_mem_stretch(unsigned long *first, unsigned long *n)
{
	unsigned long step = SZ_2M >> PAGE_SHIFT, pfn, from = 0;
	bool movable = false;
	int nid;

	*n = 0;
	for_each_online_node(nid) {
		unsigned long end = pgdat_end_pfn(NODE_DATA(nid));
		struct zone *was = NULL, *zone;

		for (pfn = ALIGN(NODE_DATA(nid)->node_start_pfn, step); pfn + step <= end; pfn += step) {
			zone = fki_pages_zone(pfn, step);
			if (zone != was)
				from = pfn;
			was = zone;
			if (zone && (zone_idx(zone) == ZONE_MOVABLE) >= movable &&
			    ((zone_idx(zone) == ZONE_MOVABLE) > movable || pfn + step - from > *n)) {
				movable = zone_idx(zone) == ZONE_MOVABLE;
				*first = from;
				*n = pfn + step - from;
			}
			cond_resched();
		}
	}
}

static void fki_mem_map(struct fki_mem *m, unsigned long pfn, unsigned long n, bool held)
{
	spin_lock(&fki_mems_lock);
	if (held) {
		bitmap_set(m->held, pfn - m->first, n);
		m->held_n += n;
	} else {
		bitmap_clear(m->held, pfn - m->first, n);
		m->held_n -= n;
	}
	spin_unlock(&fki_mems_lock);
}

/*
 * What is taken at a time: a page Linux cannot move costs the piece it is in, and each call waits for every CPU. Outside
 * ZONE_MOVABLE Linux gives up nothing of a pageblock (16 or 32 MiB with 16 KiB pages, mostly 2 with 4 KiB ones) with a page in
 * it that it cannot move, and the foreign kernel's pages are such: there a pageblock is taken whole, or the rest of it is out
 * of reach.
 */
#define FKI_CHUNK (SZ_32M >> PAGE_SHIFT)
#define FKI_PIECE (SZ_2M >> PAGE_SHIFT)

/* The range's first head pages, taken: from the first place on, on a chunk's boundary, where Linux gives them all up. */
static int fki_mem_head(struct fki_mem *m, unsigned long head)
{
	unsigned long end = m->first + m->n, base, pfn, to;

	for (base = ALIGN(m->first, FKI_CHUNK); base + head <= end; base = ALIGN(to, FKI_CHUNK)) {
		for (pfn = base; pfn < base + head; pfn = to) {
			to = min(ALIGN(pfn + 1, FKI_CHUNK), base + head);
			if (fatal_signal_pending(current) || fki_pages_take(pfn, to - pfn))
				break;
			cond_resched();
		}
		if (pfn >= base + head) {
			m->first = base;
			m->n = end - base;
			return 0;
		}
		if (pfn > base)
			p_free_contig(base, pfn - base);
		if (fatal_signal_pending(current))
			return -EINTR;
	}
	return -EBUSY;
}

/* More of the range, from its start on, until want pages or some more are held: what Linux gives up now, in such pieces. */
static void fki_mem_fill(struct fki_mem *m, unsigned long want, unsigned long piece)
{
	unsigned long i, to, n;

	for (i = 0; m->held_n < want && !fatal_signal_pending(current); i = to) {
		i = find_next_zero_bit(m->held, m->n, i);
		if (i >= m->n)
			break;
		to = min(ALIGN(m->first + i + 1, piece) - m->first, m->n);
		to = find_next_bit(m->held, to, i);
		n = to - i;
		if (!fki_pages_take(m->first + i, n))
			fki_mem_map(m, m->first + i, n, true);
		cond_resched();
	}
}

/*
 * The pages that are the foreign kernel's back to Linux. One the host still holds (a program that shows the foreign kernel's
 * last frame, a driver's pin) may stay so for as long as that program likes, and nothing here waits for it: fki's own
 * reference goes, and whoever lets go of the last one frees the page, as with any page of Linux's. Nobody new can get hold
 * of one, the range being off fki_mems. (free_contig_range() warns of such pages before 7.4.)
 */
static void fki_mem_release(struct fki_mem *m)
{
	unsigned long i, to, pfn, held, late = 0;

	for (i = 0; (i = find_next_bit(m->held, m->n, i)) < m->n; i = to) {
		to = find_next_zero_bit(m->held, m->n, i);
		to = min(to, i + FKI_CHUNK);
		held = fki_pages_held(m->first + i, m->first + to - 1);
		if (!held)
			p_free_contig(m->first + i, to - i);
		for (pfn = m->first + i; held && pfn < m->first + to; pfn++)
			put_page(pfn_to_page(pfn));
		late += held;
		cond_resched();
	}
	if (late)
		pr_info("fki: the host still holds %lu KiB of the memory of a foreign kernel that is gone: Linux has it back once it is let go\n",
			late << (PAGE_SHIFT - 10));
}

static int fki_mem_from_linux(struct fki_mem *m, unsigned long head, unsigned long min, unsigned long want, unsigned long max)
{
	unsigned long *map, piece = FKI_PIECE;
	int err, try;

	if (!p_alloc_contig_range || !p_free_contig)
		return -ENOENT;
	fki_mem_stretch(&m->first, &m->n);
	/* a page Linux cannot move at first is mostly one under I/O: again, for some seconds */
	for (try = 1; (err = fki_mem_head(m, head)) == -EBUSY && try < 10; try++)
		msleep(250);
	if (err) {
		pr_warn("fki: Linux has no %lu MiB in one piece to give up, of %lu MiB from %#lx on\n", head >> (20 - PAGE_SHIFT),
			m->n >> (20 - PAGE_SHIFT), m->first << PAGE_SHIFT);
		return err;
	}
	m->n = min(m->n, max);
	map = kvcalloc(BITS_TO_LONGS(m->n), sizeof(long), GFP_KERNEL);
	if (!map) {
		p_free_contig(m->first, head);
		return -ENOMEM;
	}
	m->held = map;
	fki_mem_map(m, m->first, head, true);
	if (page_zonenum(pfn_to_page(m->first)) != ZONE_MOVABLE)
		piece = max(piece, pageblock_nr_pages);
	fki_mem_fill(m, want, FKI_CHUNK);
	for (try = 1; m->held_n < want && try < 4; try++) {
		fki_mem_fill(m, want, piece);
		if (m->held_n < want)
			msleep(250);
	}
	if (m->held_n < min || fatal_signal_pending(current)) {
		pr_warn("fki: Linux gives up %lu MiB of the %lu from %#lx on, and the foreign kernel starts with %lu or more\n",
			m->held_n >> (20 - PAGE_SHIFT), m->n >> (20 - PAGE_SHIFT), m->first << PAGE_SHIFT, min >> (20 - PAGE_SHIFT));
		fki_mem_release(m);
		kvfree(map);
		return -EBUSY;
	}
	return 0;
}

static int fki_mem_from_carve(struct fki_mem *m, unsigned long min, unsigned long max)
{
	int err;

	if (carve_base & (PMD_SIZE - 1)) {
		pr_err("fki: carve_base %#lx is not on a boundary of %lu MiB\n", carve_base, PMD_SIZE >> 20);
		return -EINVAL;
	}
	err = fki_carve_check(carve_base, carve_mb << 20);
	if (err)
		return err;
	if (!fki_carve_map())
		return -ENOMEM;
	m->first = PHYS_PFN(carve_base);
	m->n = min(PHYS_PFN(range_len(&carve_pgmap.range)), max);
	if (m->n < min)
		return -ENOSPC;
	memset(carve_va, 0, m->n << PAGE_SHIFT);
	return 0;
}

static bool fki_carve_used(void)
{
	struct fki_mem *m;

	list_for_each_entry(m, &fki_mems, list)
		if (!m->held)
			return true;
	return false;
}

int fki_mem_open(unsigned long head, unsigned long min, unsigned long want, unsigned long max, struct fki_region *r)
{
	struct fki_mem *m;
	int err = fki_resolve();

	if (err)
		return err;
	if (!head || head > min || min > want || want > max || max > ULONG_MAX - SZ_2M)
		return -EINVAL;
	head = ALIGN(head, SZ_2M) >> PAGE_SHIFT;
	min = ALIGN(min, SZ_2M) >> PAGE_SHIFT;
	want = ALIGN(want, SZ_2M) >> PAGE_SHIFT;
	max = ALIGN(max, SZ_2M) >> PAGE_SHIFT;
	head = min(ALIGN(head, FKI_CHUNK), max);
	min = max(min, head);
	want = max(want, head);
	m = kzalloc(sizeof(*m), GFP_KERNEL);
	if (!m)
		return -ENOMEM;
	mutex_lock(&fki_mem_lock);
	err = carve_mb && !fki_carve_used() ? fki_mem_from_carve(m, min, max) : fki_mem_from_linux(m, head, min, want, max);
	if (err) {
		mutex_unlock(&fki_mem_lock);
		kfree(m);
		return err;
	}
	spin_lock(&fki_mems_lock);
	list_add(&m->list, &fki_mems);
	spin_unlock(&fki_mems_lock);
	mutex_unlock(&fki_mem_lock);
	r->va = page_address(pfn_to_page(m->first));
	r->pa = PFN_PHYS(m->first);
	r->size = m->n << PAGE_SHIFT;
	r->handle = m;
	return 0;
}
EXPORT_SYMBOL(fki_mem_open);

void fki_mem_close(struct fki_region *r)
{
	struct fki_mem *m = r->handle;

	mutex_lock(&fki_mem_lock);
	spin_lock(&fki_mems_lock);
	list_del(&m->list);	/* no new holders from here */
	spin_unlock(&fki_mems_lock);
	mutex_unlock(&fki_mem_lock);
	if (m->held)
		fki_mem_release(m);
	kvfree(m->held);
	kfree(m);
}
EXPORT_SYMBOL(fki_mem_close);

/* (no lock: only the foreign kernel's own calls, which ask this, change its map) */
int fki_mem_held(const struct fki_region *r, fki_u64 pa, fki_u64 *len)
{
	const struct fki_mem *m = r->handle;
	unsigned long i, end;
	bool held;

	if (pa < r->pa || pa - r->pa >= r->size)
		return -EFAULT;
	i = (pa - r->pa) >> PAGE_SHIFT;
	held = !m->held || test_bit(i, m->held);
	end = !m->held ? m->n : held ? find_next_zero_bit(m->held, m->n, i) : find_next_bit(m->held, m->n, i);
	*len = r->pa + ((fki_u64)end << PAGE_SHIFT) - pa;
	return held;
}
EXPORT_SYMBOL(fki_mem_held);

static int fki_mem_give_body(struct fki_mem *m, unsigned long pfn, unsigned long n)
{
	unsigned long i;

	if (page_zonenum(pfn_to_page(pfn)) != ZONE_MOVABLE && !IS_ALIGNED(pfn | n, pageblock_nr_pages))
		return -EOPNOTSUPP;		/* Linux could not give it back beside the rest of its pageblock (FKI_CHUNK) */
	for (i = pfn - m->first; i < pfn - m->first + n; i++)
		if (!test_bit(i, m->held))
			return -EINVAL;		/* some of it Linux's already */
	spin_lock(&fki_mems_lock);
	for (i = 0; i < n; i++)
		if (page_count(pfn_to_page(pfn + i)) != 1) {
			spin_unlock(&fki_mems_lock);
			return -EBUSY;		/* a host service holds it (fki_foreign_page) */
		}
	bitmap_clear(m->held, pfn - m->first, n);	/* from here fki_foreign_page refuses them */
	m->held_n -= n;
	spin_unlock(&fki_mems_lock);
	p_free_contig(pfn, n);
	return 0;
}

static int fki_mem_take_body(struct fki_mem *m, unsigned long pfn, unsigned long n)
{
	unsigned long i = pfn - m->first;
	int err;

	if (find_next_bit(m->held, i + n, i) < i + n)
		return -EINVAL;			/* some of it the foreign kernel's already */
	err = fki_pages_take(pfn, n);
	if (!err)
		fki_mem_map(m, pfn, n, true);
	return err;
}

struct fki_mem_args { struct fki_region *r; fki_u64 pa, len; int take, ret; };

static void fki_mem_thunk(void *p)
{
	struct fki_mem_args *a = p;
	struct fki_mem *m = a->r->handle;

	if (!a->len || ((a->pa | a->len) & ~PAGE_MASK)) {
		a->ret = -EINVAL;
		return;
	}
	if (a->pa < a->r->pa || a->pa - a->r->pa >= a->r->size || a->len > a->r->size - (a->pa - a->r->pa)) {
		a->ret = -EFAULT;
		return;
	}
	if (!m->held) {
		a->ret = -EOPNOTSUPP;		/* the carve-out is no memory of Linux's */
		return;
	}
	local_irq_enable();
	preempt_enable();
	mutex_lock(&fki_mem_lock);
	a->ret = a->take ? fki_mem_take_body(m, PHYS_PFN(a->pa), PHYS_PFN(a->len)) : fki_mem_give_body(m, PHYS_PFN(a->pa), PHYS_PFN(a->len));
	mutex_unlock(&fki_mem_lock);
	preempt_disable();
	local_irq_disable();
}

int fki_mem_give(struct fki_region *r, fki_u64 pa, fki_u64 len)
{
	struct fki_mem_args a = { r, pa, len, 0, -EIO };

	fki_linux_runs_ext(fki_mem_thunk, &a);
	return a.ret;
}
EXPORT_SYMBOL(fki_mem_give);

int fki_mem_take(struct fki_region *r, fki_u64 pa, fki_u64 len)
{
	struct fki_mem_args a = { r, pa, len, 1, -EIO };

	fki_linux_runs_ext(fki_mem_thunk, &a);
	return a.ret;
}
EXPORT_SYMBOL(fki_mem_take);

int fki_contig_alloc(unsigned long size, struct fki_region *r)
{
	unsigned long n = 1;
	struct page *pg;
	int err = fki_resolve();

	if (err)
		return err;
	if (!p_alloc_contig || !p_free_contig)
		return -ENOENT;
	while ((n << PAGE_SHIFT) < size)
		n <<= 1;
	pg = p_alloc_contig(n, GFP_KERNEL | __GFP_NOWARN, numa_node_id(), NULL);
	if (!pg)
		return -ENOMEM;
	r->va = page_address(pg);
	memset(r->va, 0, n << PAGE_SHIFT);
	r->pa = page_to_phys(pg);
	r->size = n << PAGE_SHIFT;
	r->handle = pg;
	return 0;
}
EXPORT_SYMBOL(fki_contig_alloc);

void fki_contig_free(struct fki_region *r)
{
	p_free_contig(page_to_pfn((struct page *)r->handle), r->size >> PAGE_SHIFT);
}
EXPORT_SYMBOL(fki_contig_free);

unsigned int fki_page_shift(void)
{
	return PAGE_SHIFT;
}
EXPORT_SYMBOL(fki_page_shift);

unsigned long fki_stack_align(void)
{
	return 2 * THREAD_SIZE;	/* the entry code's test is of bit THREAD_SHIFT of sp */
}
EXPORT_SYMBOL(fki_stack_align);

/* ---- top foreign window ---- */

/*
 * The TTBR1 formats the window supports, read from TCR_EL1 (the runtime truth: a 52-bit build booted with
 * arm64.nolva has fewer levels than CONFIG_PGTABLE_LEVELS says). The window's descriptors go into a level-1 table:
 * - 4K granule, 48-bit VA, 4 levels: L0 has 512 entries and the window's L1 hangs off the top one, L0[511]; an
 *   L1 entry maps 1 GiB.
 * - 16K granule, 48-bit VA, 4 levels: L0 has 2 entries and the window's L1 hangs off the top one, L0[1]; an L1
 *   entry maps 64 GiB.
 * - 16K granule, 47-bit VA, 3 levels: TTBR1 points at the L1 table itself, which always exists. That table is
 *   swapper_pg_dir, which Linux maps read-only: fki_window_set() writes its entries through Linux's set_swapper_pgd().
 */
static unsigned long long *fki_window_root;	/* the L1 table fki_window_l1() gave when it is swapper_pg_dir, or NULL */

static bool fki_window_format(unsigned int *va_bits)
{
	u64 tcr = read_sysreg(tcr_el1);
	u64 tg1;

	if (tcr & BIT_ULL(59))	/* TCR_EL1.DS: 52-bit output addresses (FEAT_LPA2) */
		return false;
	if (PAGE_SIZE == SZ_4K)
		tg1 = TCR_TG1_4K;
	else if (PAGE_SIZE == SZ_16K)
		tg1 = TCR_TG1_16K;
	else
		return false;
	if ((tcr & TCR_TG1_MASK) != tg1)
		return false;
	if ((tcr & TCR_T1SZ_MASK) == TCR_T1SZ(48))
		*va_bits = 48;
	else if (PAGE_SIZE == SZ_16K && (tcr & TCR_T1SZ_MASK) == TCR_T1SZ(47))
		*va_bits = 47;
	else
		return false;
	return true;
}

int fki_window_l1(unsigned long va, unsigned long long **l1_va, fki_u64 *l1_pa)
{
	/* each table level resolves PAGE_SHIFT - 3 bits; the root is L1 when the VA leaves fewer than that above it */
	const unsigned int bits = PAGE_SHIFT - 3, l0_shift = PAGE_SHIFT + 3 * bits;
	const u64 oa_mask = GENMASK_ULL(47, PAGE_SHIFT);
	unsigned int va_bits, top;
	u64 ttbr1, l0_pa, e;
	u64 *l0;
	pgd_t *pgdp;
	p4d_t *p4dp;
	unsigned int idx;
	int err;

	if (!l1_va || !l1_pa)
		return -EINVAL;
	if (!fki_window_format(&va_bits)) {
		pr_err("fki: unsupported TTBR1 page-table format (need 4K pages with a 48-bit VA, or 16K pages with a 47- or 48-bit VA; no LPA2)\n");
		return -EOPNOTSUPP;
	}
	if ((va >> va_bits) != (~0UL >> va_bits))
		return -EINVAL;

	ttbr1 = read_sysreg(ttbr1_el1) & GENMASK_ULL(47, 1);
	l0_pa = ttbr1 & oa_mask;
	l0 = phys_to_virt(l0_pa);
	if (va_bits <= l0_shift) {	/* no L0: the root is the L1 table, swapper_pg_dir */
		err = fki_resolve();
		if (err)
			return err;
		if (!p_swapper_pg_dir || !p_kimage_voffset || !p_set_swapper_pgd ||
		    ((unsigned long)p_swapper_pg_dir - *p_kimage_voffset) != l0_pa) {
			pr_err("fki: TTBR1 root %#llx is not swapper_pg_dir, or set_swapper_pgd is missing\n", l0_pa);
			return -EOPNOTSUPP;
		}
		fki_window_root = (unsigned long long *)l0;
		*l1_pa = l0_pa;
		*l1_va = fki_window_root;
		return 0;
	}
	top = (1U << (va_bits - l0_shift)) - 1;
	idx = (va >> l0_shift) & top;

	e = READ_ONCE(l0[idx]);
	if ((e & P4D_TYPE_MASK) == P4D_TYPE_TABLE) {
		*l1_pa = e & oa_mask;
		*l1_va = phys_to_virt(*l1_pa);
		return 0;
	}
	if (e != 0)
		return -EBUSY;
	if (idx != top) {
		pr_err("fki: refusing to allocate TTBR1 L1 table outside top L0 slot (L0[%u])\n", idx);
		return -EOPNOTSUPP;
	}

	err = fki_resolve();
	if (err)
		return err;
	if (!p_init_mm || !p_swapper_pg_dir || !p_pud_alloc || !p_kimage_voffset) {
		pr_err("fki: cannot allocate TTBR1 L1 table: missing init_mm/swapper_pg_dir/__pud_alloc\n");
		return -EOPNOTSUPP;
	}
	if (p_init_mm->pgd != p_swapper_pg_dir ||
	    ((unsigned long)p_swapper_pg_dir - *p_kimage_voffset) != l0_pa) {
		pr_err("fki: TTBR1 root %#llx does not match swapper_pg_dir\n", l0_pa);
		return -EOPNOTSUPP;
	}

	pgdp = pgd_offset(p_init_mm, va);
	p4dp = p4d_offset(pgdp, va);
	if ((unsigned long)p4dp != (unsigned long)p_swapper_pg_dir + idx * sizeof(u64)) {
		pr_err("fki: swapper_pg_dir p4d offset mismatch for L0[%u]\n", idx);
		return -EOPNOTSUPP;
	}
	err = p_pud_alloc(p_init_mm, p4dp, va);
	if (err)
		return err;

	e = READ_ONCE(l0[idx]);
	if ((e & P4D_TYPE_MASK) != P4D_TYPE_TABLE)
		return e ? -EBUSY : -EIO;
	*l1_pa = e & oa_mask;
	*l1_va = phys_to_virt(*l1_pa);
	pr_info("fki: Linux allocated L1 table at phys %#llx for TTBR1 L0[%u]\n", *l1_pa, idx);

	return 0;
}
EXPORT_SYMBOL(fki_window_l1);

void fki_window_set(unsigned long long *slot, fki_u64 desc)
{
	if (fki_window_root && slot >= fki_window_root && slot < fki_window_root + PAGE_SIZE / sizeof(*slot))
		p_set_swapper_pgd(p_swapper_pg_dir + (slot - fki_window_root), __pgd(desc));
	else
		WRITE_ONCE(*slot, desc);
	dsb(ishst);
	__tlbi(vmalle1is);
	dsb(ish);
	isb();
}
EXPORT_SYMBOL(fki_window_set);

/* ---- Linux-compliant alternate stack & DAIF preservation ---- */

static void *fki_alt_stack[NR_CPUS];
#define FKI_ALT_STACK_ORDER get_order(2 * THREAD_SIZE)

asm(
"	.pushsection .text\n"
"	.type	fki_run_on_stack, %function\n"
"fki_run_on_stack:\n"
"	hint	#34\n"
"	stp	x29, x30, [sp, #-16]!\n"
"	mov	x29, sp\n"
"	mov	x9, sp\n"
"	mov	sp, x2\n"
"	stp	x9, xzr, [sp, #-16]!\n"
"	mov	x9, x0\n"
"	mov	x0, x1\n"
"	blr	x9\n"
"	ldp	x9, xzr, [sp], #16\n"
"	mov	sp, x9\n"
"	ldp	x29, x30, [sp], #16\n"
"	ret\n"
"	.size	fki_run_on_stack, . - fki_run_on_stack\n"
"	.popsection\n");
void fki_run_on_stack(void (*fn)(void *), void *arg, void *top);

void fki_arch_linux_runs(void (*fn)(void *), void *arg)
{
	unsigned long daif = read_sysreg(daif);
	unsigned long sp = current_stack_pointer;
	int cpu = smp_processor_id();

	/*
	 * Linux's own state with interrupts off: the foreign context masks debug exceptions and SError too, and Linux runs
	 * here up to a task switch, which warns of any other mask ("Unexpected DAIF value: 0x3c0 (expected 0xc0)", from
	 * debug_switch_state in a newer kernel)
	 */
	write_sysreg(DAIF_PROCCTX_NOIRQ, daif);
	if (on_task_stack(current, sp, 1))
		fn(arg);
	else
		fki_run_on_stack(fn, arg, (char *)fki_alt_stack[cpu] + THREAD_SIZE);
	write_sysreg(daif, daif);
}

static void fki_read_mpidr(void *p) { *(u64 *)p = read_cpuid_mpidr(); }

int fki_cpu_mpidr(int cpu, fki_u64 *mpidr)
{
	u64 v = 0;
	int err;

	cpu = fki_cpu_map(cpu);

	if (cpu < 0 || cpu >= nr_cpu_ids || !cpu_online(cpu))
		return -EINVAL;
	err = smp_call_function_single(cpu, fki_read_mpidr, &v, 1);
	*mpidr = v;
	return err;
}
EXPORT_SYMBOL(fki_cpu_mpidr);

/* ---- FKI v1 EL0-host primitives (unsupported on native EL1 arm64) ---- */

int fki_kmem_alloc(unsigned long size, unsigned long high_va, fki_u64 pa_base, struct fki_region *r) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_kmem_alloc);
int fki_kmem_alias(struct fki_region *r, unsigned long va, unsigned long size) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_kmem_alias);
void fki_kmem_free(struct fki_region *r) {}
EXPORT_SYMBOL(fki_kmem_free);
int fki_high_map(unsigned long va, fki_u64 xpa, unsigned long size, int prot) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_high_map);
void fki_high_unmap(unsigned long va, unsigned long size) {}
EXPORT_SYMBOL(fki_high_unmap);
void fki_high_flush(void) {}
EXPORT_SYMBOL(fki_high_flush);
int fki_high_txn_begin(unsigned long va, unsigned long size, void **handle_out)
{
	if (handle_out)
		*handle_out = NULL;
	return -EOPNOTSUPP;
}
EXPORT_SYMBOL(fki_high_txn_begin);
void fki_high_txn_restore(void *txn) {}
EXPORT_SYMBOL(fki_high_txn_restore);
void fki_high_txn_end(void *txn) {}
EXPORT_SYMBOL(fki_high_txn_end);
int fki_high_read_u64x2(unsigned long va, fki_u64 *out0, fki_u64 *out1)
{
	fki_u64 pair[2];

	if (!out0 || !out1 || (va & 7UL) || va < 0xffffff8000000000UL || va > 0xfffffffc00000000UL - sizeof(pair))
		return -EFAULT;
	if (copy_from_kernel_nofault(pair, (const void *)va, sizeof(pair)) != 0)
		return -EFAULT;
	*out0 = pair[0];
	*out1 = pair[1];
	return 0;
}
EXPORT_SYMBOL(fki_high_read_u64x2);
void fki_icache_flush(unsigned long va, unsigned long size)
{
	(void)va;
	(void)size;
	asm volatile("dsb ish; ic ialluis; dsb ish; isb" ::: "memory");
}
EXPORT_SYMBOL(fki_icache_flush);

void *fki_as_create(void) { return NULL; }
EXPORT_SYMBOL(fki_as_create);
void fki_as_destroy(void *as) {}
EXPORT_SYMBOL(fki_as_destroy);
int fki_as_map(void *as, unsigned long va, fki_u64 xpa, unsigned long size, int prot) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_as_map);
void fki_as_unmap(void *as, unsigned long va, unsigned long size) {}
EXPORT_SYMBOL(fki_as_unmap);
void fki_as_flush(void *as) {}
EXPORT_SYMBOL(fki_as_flush);

void *fki_utcb_create(void *as) { return NULL; }
EXPORT_SYMBOL(fki_utcb_create);
void fki_utcb_destroy(void *utcb) {}
EXPORT_SYMBOL(fki_utcb_destroy);
int fki_utcb_set_as(void *utcb, void *as) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_utcb_set_as);
int fki_utcb_set_pac(void *utcb, const struct fki_pac_keys *keys) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_utcb_set_pac);
int fki_utcb_run(void *utcb, struct fki_utcb_regs *regs, struct fki_utcb_stop *stop) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_utcb_run);
int fki_utcb_resume(void *utcb, struct fki_utcb_regs *regs, struct fki_utcb_stop *stop) { return -ENOSYS; }
EXPORT_SYMBOL(fki_utcb_resume);
int fki_utcb_sync_regs(void *utcb, struct fki_utcb_regs *regs) { return -ENOSYS; }
EXPORT_SYMBOL(fki_utcb_sync_regs);
int fki_utcb_fpu_read(void *utcb, void *buf, unsigned long len) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_utcb_fpu_read);
int fki_utcb_fpu_write(void *utcb, const void *buf, unsigned long len) { return -EOPNOTSUPP; }
EXPORT_SYMBOL(fki_utcb_fpu_write);

/* ---- arch init / exit ---- */

static void fki_free_alt_stacks(void)
{
	int cpu;

	for_each_possible_cpu(cpu) {
		if (fki_alt_stack[cpu])
			free_pages((unsigned long)fki_alt_stack[cpu], FKI_ALT_STACK_ORDER);
		fki_alt_stack[cpu] = NULL;
	}
}

#define FKI_TCR_DS	BIT_ULL(59)	/* TCR_EL1.DS: 52-bit output addresses with 4K pages (FEAT_LPA2) */
#define FKI_TCR2_PIE	BIT_ULL(1)	/* TCR2_EL1.PIE: stage 1 permission indirection (FEAT_S1PIE) */

int fki_arch_init(void)
{
	int cpu;

	/*
	 * These hosts are refused here, before a foreign kernel can be started on them (docs/hosted-service.md, 2.1):
	 * - 64 KB pages. The foreign kernel's own tables, which the hardware walks from Linux's (fki_window_l1), are
	 *   built for the host's granule (fki_page_shift), and a foreign kernel is built for 4 KB or for 16 KB.
	 * - no pointer authentication. fki_enter() switches the keys whatever fki_caps() said: without FEAT_PAuth (or with
	 *   it hidden from this kernel) those registers are an undefined instruction, taken in the kernel with interrupts
	 *   off on the first entry.
	 * - 52-bit addresses (FEAT_LPA2). Descriptor bits 9:8 are then output address bits 51:50, where the foreign
	 *   kernel's descriptors keep their shareability, and with a 52-bit VA Linux's tables have a level more than
	 *   fki_window_l1() reads. arm64.nolva on the command line keeps Linux at 48 bits.
	 * - stage 1 permission indirection (FEAT_S1PIE), when Linux has turned it on (TCR2_EL1.PIE). PIR_EL1 then decides
	 *   what the foreign kernel's descriptors allow, by Linux's encoding: the bootstrap window's blocks (UXN, no DBM)
	 *   are Linux's read-only kernel text there, and the image copy into them faults.
	 * Linux at EL2 (a bare-metal kernel, which is there with VHE) is not refused. The foreign kernel is entered at
	 * Linux's own exception level, and with VHE the EL1 registers it names are EL2's, as they are for Linux.
	 */
	if (PAGE_SHIFT != 12 && PAGE_SHIFT != 14) {
		pr_err("fki: this kernel has %lu KB pages: a foreign kernel's own tables, plugged into Linux's, are 4 KB or 16 KB ones\n", PAGE_SIZE >> 10);
		return -ENODEV;
	}
	if (read_sysreg(tcr_el1) & FKI_TCR_DS) {
		pr_err("fki: this kernel uses 52-bit addresses (FEAT_LPA2) and a foreign kernel's page tables have 48: boot with arm64.nolva\n");
		return -ENODEV;
	}
	if (cpuid_feature_extract_unsigned_field(read_sysreg_s(SYS_ID_AA64MMFR3_EL1), ID_AA64MMFR3_EL1_TCRX_SHIFT) &&
	    (read_sysreg_s(SYS_TCR2_EL1) & FKI_TCR2_PIE)) {
		pr_err("fki: stage 1 permission indirection (FEAT_S1PIE) is on, and a foreign kernel's descriptors use the permission bits it reinterprets\n");
		return -ENODEV;
	}
	if (is_kernel_in_hyp_mode())
		pr_info("fki: Linux runs at EL2 (VHE): the foreign kernel is entered there, its EL1 registers are EL2's\n");
	if (!system_supports_address_auth()) {
		pr_err("fki: no pointer authentication (FEAT_PAuth) on this CPU, or this kernel does not use it: the foreign kernel's entry switches its keys\n");
		return -ENODEV;
	}
	for_each_possible_cpu(cpu) {
		struct page *pg = alloc_pages(GFP_KERNEL, FKI_ALT_STACK_ORDER);

		if (!pg) {
			fki_free_alt_stacks();
			return -ENOMEM;
		}
		fki_alt_stack[cpu] = page_address(pg);
	}
	if (carve_mb)
		pr_info("fki: %lu MiB at %#lx for a foreign kernel's memory (outside the host's)\n", carve_mb, carve_base);
	return 0;
}

void fki_arch_exit(void)
{
	if (carve_va) {
		unsigned int n = 0;

		while (fki_pages_held(PHYS_PFN(carve_pgmap.range.start), PHYS_PFN(carve_pgmap.range.end))) {
			if (n++ % 100 == 0)
				pr_warn("fki: the host still holds pages of the carve-out; waiting for them\n");
			msleep(100);
		}
		memunmap_pages(&carve_pgmap);
	}
	fki_free_alt_stacks();
}
