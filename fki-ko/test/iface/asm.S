/* SPDX-License-Identifier: GPL-2.0-only */
/* What the foreign side of ifacetest (main.c) does that C cannot say: run on its own stack, use the FP/SIMD registers,
 * fault at a known pc. */
	.text

/* long ifacetest_on_stack(long (*fn)(void *), void *arg, void *top): fn(arg) on the stack that ends at top */
	.globl	ifacetest_on_stack
	.type	ifacetest_on_stack, %function
ifacetest_on_stack:
	hint	#34
	stp	x29, x30, [sp, #-16]!
	mov	x29, sp
	mov	x9, sp
	mov	sp, x2
	stp	x9, xzr, [sp, #-16]!
	mov	x9, x0
	mov	x0, x1
	blr	x9
	ldp	x9, xzr, [sp], #16
	mov	sp, x9
	ldp	x29, x30, [sp], #16
	ret
	.size	ifacetest_on_stack, . - ifacetest_on_stack

/* void ifacetest_simd(unsigned char b): every FP/SIMD register full of b, FPSR and FPCR cleared */
	.globl	ifacetest_simd
	.type	ifacetest_simd, %function
ifacetest_simd:
	hint	#34
	.irp	n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
	dup	v\n\().16b, w0
	.endr
	msr	fpsr, xzr
	msr	fpcr, xzr
	ret
	.size	ifacetest_simd, . - ifacetest_simd

/* unsigned long ifacetest_peek(unsigned long addr): loads from addr; when that faults, what the fault's handler left in x1 */
	.globl	ifacetest_peek
	.type	ifacetest_peek, %function
ifacetest_peek:
	hint	#34
	mov	x1, #0
	.globl	ifacetest_peek_insn
ifacetest_peek_insn:
	ldr	x1, [x0]
	mov	x0, x1
	ret
	.size	ifacetest_peek, . - ifacetest_peek

/* unsigned long ifacetest_undef(void): an undefined instruction; what its handler left in x1 */
	.globl	ifacetest_undef
	.type	ifacetest_undef, %function
ifacetest_undef:
	hint	#34
	mov	x1, #0
	.globl	ifacetest_undef_insn
ifacetest_undef_insn:
	.inst	0x00000000
	mov	x0, x1
	ret
	.size	ifacetest_undef, . - ifacetest_undef

/*
 * The guard's foreign kernel (t=guard): code on a page and a stack of its own, which ends in no orderly way.
 * void ifacetest_run(void *code, void *sp, const struct fki_pac_keys *keys): fki_enter(), then code with sp as it is given.
 * ifacetest_out: out of there from any point, with nothing in the registers, as xnu_world_fault_abort (xnu-ko/world.S);
 * ifacetest_run then returns. One save area for each CPU, by MPIDR's Aff0 (QEMU's virt has up to 8 there).
 */
.macro SAVE_AREA reg
	mrs	\reg, mpidr_el1
	and	\reg, \reg, #0xf
	lsl	\reg, \reg, #9
	adrp	x10, ifacetest_saved
	add	x10, x10, :lo12:ifacetest_saved
	add	\reg, \reg, x10
.endm
	.globl	ifacetest_run
	.type	ifacetest_run, %function
ifacetest_run:
	hint	#34
	SAVE_AREA x9
	stp	x19, x20, [x9, #0]
	stp	x21, x22, [x9, #16]
	stp	x23, x24, [x9, #32]
	stp	x25, x26, [x9, #48]
	stp	x27, x28, [x9, #64]
	stp	x29, x30, [x9, #80]
	mov	x10, sp
	stp	x10, x18, [x9, #96]
	mrs	x10, vbar_el1
	mrs	x11, sp_el0
	stp	x10, x11, [x9, #112]
	mrs	x10, sctlr_el1
	str	x10, [x9, #128]
	mov	x19, x0
	mov	x20, x1
	mov	x0, x2
	add	x1, x9, #160		/* Linux's keys */
	bl	fki_enter
	SAVE_AREA x9
	str	x0, [x9, #136]
	msr	daifset, #0xf
	mov	sp, x20
	br	x19
	.size	ifacetest_run, . - ifacetest_run

	.globl	ifacetest_out
	.type	ifacetest_out, %function
ifacetest_out:
	hint	#34
	msr	daifset, #0xf
	msr	spsel, #1
	SAVE_AREA x9
	ldp	x10, x11, [x9, #112]
	msr	vbar_el1, x10
	msr	sp_el0, x11
	ldr	x10, [x9, #128]
	msr	sctlr_el1, x10
	isb
	ldp	x10, x18, [x9, #96]
	mov	sp, x10
	ldr	x0, [x9, #136]
	add	x1, x9, #160
	bl	fki_leave
	SAVE_AREA x9
	ldp	x19, x20, [x9, #0]
	ldp	x21, x22, [x9, #16]
	ldp	x23, x24, [x9, #32]
	ldp	x25, x26, [x9, #48]
	ldp	x27, x28, [x9, #64]
	ldp	x29, x30, [x9, #80]
	ret
	.size	ifacetest_out, . - ifacetest_out

	.bss
	.balign 16
ifacetest_saved:
	.skip	16 * 512
	.previous
