#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# A minimal arm64 Linux for qemu-system-aarch64 -M virt that fki.ko and xnu.ko load on: tinyconfig, a PL011 console, an
# initramfs, modules with kprobes and kallsyms, COMPACTION and MEMORY_HOTREMOVE (with them Linux gives up pages it has in
# use: fki_mem_open; no CMA), TRANSPARENT_HUGEPAGE, KASLR and KPTI (as distributions have them; the first decides the size of
# a pageblock), ZONE_DEVICE (fki's carve-out), PAC, KVM (so that a CPU with VHE keeps Linux at EL2), dma-bufs (fki's
# XNU_HOSTCALL_FOREIGN_DMABUF; SYNC_FILE turns them on, they have no switch of their own), and loop and HFS+ (run-xnu.sh puts launchd on the hosted system's disk).
#   build-kernel.sh LINUX_SRC OUT 4k-48|16k-48|16k-47      writes OUT/arch/arm64/boot/Image and prepares OUT for modules
set -euo pipefail
SRC=$1 OUT=$2 LAYOUT=$3
case $LAYOUT in
  4k-48) PAGES=ARM64_4K_PAGES VA=ARM64_VA_BITS_48 ;;
  16k-48) PAGES=ARM64_16K_PAGES VA=ARM64_VA_BITS_48 ;;
  16k-47) PAGES=ARM64_16K_PAGES VA=ARM64_VA_BITS_47 ;;
  *) echo "layout: 4k-48, 16k-48 or 16k-47, not $LAYOUT" >&2; exit 1 ;;
esac
mkdir -p "$OUT"
make -s -C "$SRC" O="$OUT" ARCH=arm64 tinyconfig
on=(PRINTK TTY SERIAL_AMBA_PL011 SERIAL_AMBA_PL011_CONSOLE BLK_DEV_INITRD BINFMT_ELF DEVTMPFS DEVTMPFS_MOUNT PROC_FS SYSFS
  MODULES MODULE_UNLOAD KPROBES KALLSYMS KALLSYMS_ALL COMPACTION TRANSPARENT_HUGEPAGE MEMORY_HOTPLUG MEMORY_HOTREMOVE SPARSEMEM_VMEMMAP ZONE_DEVICE
  ARM64_PTR_AUTH ARM64_PTR_AUTH_KERNEL VIRTUALIZATION KVM SMP HOTPLUG_CPU NET NETDEVICES INET FW_LOADER BLOCK MULTIUSER FUTEX
  EPOLL HIGH_RES_TIMERS ARM_AMBA OF ARM_GIC_V3 ARM_ARCH_TIMER EXPERT MISC_FILESYSTEMS HFSPLUS_FS BLK_DEV_LOOP SYNC_FILE
  DMA_SHARED_BUFFER SUSPEND PM_DEBUG PM_SLEEP_DEBUG RTC_CLASS RTC_DRV_PL031 RANDOMIZE_BASE UNMAP_KERNEL_AT_EL0 "$PAGES" "$VA")
off=(ARM64_4K_PAGES ARM64_16K_PAGES ARM64_64K_PAGES ARM64_VA_BITS_39 ARM64_VA_BITS_47 ARM64_VA_BITS_48 ARM64_VA_BITS_52)
args=(); for o in "${off[@]}"; do args+=(-d "$o"); done; for o in "${on[@]}"; do args+=(-e "$o"); done
"$SRC"/scripts/config --file "$OUT/.config" "${args[@]}"
make -s -C "$SRC" O="$OUT" ARCH=arm64 olddefconfig
for o in "${on[@]}"; do
  grep -q "^CONFIG_$o=y" "$OUT/.config" || { echo "CONFIG_$o did not stay on" >&2; exit 1; }
done
make -s -C "$SRC" O="$OUT" ARCH=arm64 -j"$(nproc)" Image modules_prepare
