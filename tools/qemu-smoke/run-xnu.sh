#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# A hosted XNU in QEMU, with Linux at EL1 and at EL2 (VHE): fki.ko and xnu.ko built against KDIR (a tree from
# build-kernel.sh), the kernel collection KC (kc-free.bin: no Apple binaries), and a GPT disk with one journaled HFS+
# partition whose /sbin/launchd is launchd.c. XNU boots from that disk and runs launchd at EL0, which prints EL0HELLO
# lines; each of them must appear at both exception levels when KC's kernel was built for the guest kernel's translation
# page size (XNU_PAGE), and xnu.ko must refuse it when it was not.
#   run-xnu.sh KDIR KC 4k|16k WORK [CPUS (1) [linux|suspend|crash]]  (4k|16k: the XNU_PAGE KC was built with, 4096 or 16384)
# XNU's memory is a carve-out, which Linux does not have; with linux it is pages Linux hands over (fki_mem_open), from a
# zone of movable pages at EL1, and at EL2 without a word on Linux's command line about memory (and with KPTI). Some of them
# Linux cannot move when XNU starts, and 256 MiB it keeps; XnuBalloon takes them later, all of them at EL1, and lends 256 MiB.
# With suspend (Linux's pages, as run.sh starts it) Linux is suspended to idle twice while XNU runs, 4 s each, and XNU goes
# on after each, its clocks right.
# With crash (Linux's pages) XNU goes wrong in each of the ways xnu.ko's crash= has, once its user space is up: Linux gets
# its CPUs and memory back each time, unloads xnu.ko and starts XNU again, at last for a run like the others.
# Needs clang, ld64.lld (LD64 to name it), mkfs.hfsplus, sgdisk and cpio. The init program is built with $CC (default cc).
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd); P=$(cd "$D/../.." && pwd)
K=$(cd "$1" && pwd); KC=$(cd "$(dirname "$2")" && pwd)/$(basename "$2"); KC_GRANULE=$3; W=$4; CPUS=${5:-1}; MEMORY=${6:-carve}
case $KC_GRANULE in 4k|16k) ;; *) echo "the collection's granule: 4k or 16k, not $KC_GRANULE" >&2; exit 1 ;; esac
LD64=${LD64:-$(command -v ld64.lld || ls /usr/lib/llvm-*/bin/ld64.lld 2>/dev/null | sort -V | tail -1)}
[ -x "$LD64" ] || { echo "no ld64.lld (LD64=)" >&2; exit 1; }
rm -rf "$W"; mkdir -p "$W/root/dev" "$W/root/proc" "$W/root/mnt" "$W/root/lib/firmware/xnu"
cp -r "$P/fki-ko" "$P/xnu-ko" "$P/xnu-patches" "$W/"
make -s -C "$K" M="$W/fki-ko" KBUILD_MODPOST_WARN=1 modules
make -s -C "$K" M="$W/xnu-ko" KBUILD_EXTRA_SYMBOLS="$W/fki-ko/Module.symvers" KBUILD_MODPOST_WARN=1 modules

# QEMU's RAM starts at 0x40000000: Linux keeps 3 GiB (mem=3G), the 4 GiB above are fki's carve-out; or it has all 8
BALLOON_MB=256; ends="parent reaped child; halting"
CRASHES=(hang wfe null jump stack sp undef illegal vectors panic)
case $MEMORY in
  carve) linux_args=(mem=3G mem=3G); fki_args="carve_base=0x100000000 carve_mb=4096"; more=; launchd=(); init=() ;;
  linux) linux_args=(movablecore=50% kpti=1); fki_args=; more=" ram_min_mb=2048 balloon_mb=$BALLOON_MB"
       launchd=(-DSTAY); ends="parent reaped child; staying"; init=(-DBALLOON=$BALLOON_MB) ;;
  suspend) linux_args=(movablecore=50% kpti=1); fki_args=; more=" ram_min_mb=2048 suspend=1"
       launchd=(-DLINGER=60 -DSPIN); init=(-DSUSPEND=2) ;;
  crash) linux_args=(movablecore=50% movablecore=50%); fki_args=; more=" ram_min_mb=2048 hang_ms=5000"
         launchd=(-DLINGER=20 -DSPIN); init=("-DCRASH=$(printf '"%s",' "${CRASHES[@]}")") ;;
  *) echo "linux, suspend, crash or nothing, not $MEMORY" >&2; exit 1 ;;
esac

# launchd: a static image (mkstatic.py) of ld64.lld's ad-hoc signed output
clang --target=arm64-apple-macos13 -O1 -ffreestanding -fno-stack-protector -fno-builtin -fPIC "${launchd[@]}" -c "$D/launchd.c" -o "$W/launchd.o"
"$LD64" -arch arm64 -platform_version macos 13.0 13.0 -pie -e _start -headerpad 0x400 -o "$W/launchd.dyn" "$W/launchd.o"
python3 "$D/mkstatic.py" "$W/launchd.dyn" "$W/root/launchd"

# the disk: GPT, one partition from sector 2048 to the end, HFS+ made on a file of exactly its size
uuid=$(tr a-z A-Z < /proc/sys/kernel/random/uuid)
truncate -s 64M "$W/root/disk.img"
sgdisk -o -n 1:2048:0 -t 1:af00 -c 1:smoke -u 1:"$uuid" "$W/root/disk.img" > /dev/null
last=$(sgdisk -i 1 "$W/root/disk.img" | awk '/^Last sector/ { print $3 }')
sectors=$((last - 2048 + 1))
truncate -s $((sectors * 512)) "$W/part.img"
mkfs.hfsplus -J -v smoke "$W/part.img" > /dev/null
dd if="$W/part.img" of="$W/root/disk.img" bs=512 seek=2048 conv=notrunc status=none

xnu_args="mode=3 cpus=$CPUS ram_mb=3072$more image=xnu/kc-free.bin disk=/disk.img root_uuid=$uuid boot_uuid=$uuid preboot_uuid=$uuid bootargs=\\\"amfi_get_out_of_my_way=1 -v\\\""
${CC:-cc} -O1 -static -nostdlib -ffreestanding -fno-stack-protector -fno-builtin -I"$D" \
  -DPART_OFF="(2048UL * 512)" -DPART_LEN="(${sectors}UL * 512)" -DFKI_ARGS="\"$fki_args\"" \
  -DXNU_ARGS="\"$xnu_args\"" "${init[@]}" -o "$W/root/init" "$D/init-xnu.c"
cp "$W/fki-ko/fki.ko" "$W/root/fki.ko"; cp "$W/xnu-ko/xnu.ko" "$W/root/xnu.ko"; cp "$KC" "$W/root/lib/firmware/xnu/kc-free.bin"
(cd "$W/root" && find . | cpio -o -H newc --quiet > "$W/initramfs.cpio")

host=4k; grep -q '^CONFIG_ARM64_16K_PAGES=y' "$K/.config" && host=16k
bad=0
for el in 1 2; do
  virt=off; [ $el = 2 ] && virt=on
  log="$W/el$el.log"
  timeout 1500 qemu-system-aarch64 -M virt,virtualization=$virt,gic-version=3 -cpu max,pauth-impdef=on -smp 4 -m 8G \
    -nographic -no-reboot -kernel "$K/arch/arm64/boot/Image" -initrd "$W/initramfs.cpio" \
    -append "console=ttyAMA0 loglevel=7 rdinit=/init ${linux_args[el - 1]} panic=1 arm64.nolva arm64.nomops" < /dev/null |
    tr -d '\r' > "$log" || true
  grep -q "All CPU(s) started at EL$el" "$log" || { echo "EL$el: Linux did not start at EL$el"; bad=1; continue; }
  if [ $host != "$KC_GRANULE" ]; then
    if grep -q "xnu: is not the host's" "$log" && grep -q '^INIT: xnu.ko = -95$' "$log"; then
      echo "EL$el: xnu.ko refused a $KC_GRANULE kernel on a $host host, as it must"
    else
      echo "EL$el: xnu.ko did not refuse a $KC_GRANULE kernel on a $host host"; bad=1
    fi
    continue
  fi
  for l in "hello from XNU user space" "getpid() = 1" "child after fork" "$ends"; do
    if grep -qF "EL0HELLO: $l" "$log"; then echo "EL$el $CPUS CPU(s): $l"; else echo "EL$el $CPUS CPU(s): MISSING: $l"; bad=1; fi
  done
  if [ $MEMORY = linux ]; then
    # XNU started with less than its range, was handed the rest, and all of it is Linux's after the run
    grep -q "linux64: .* pages are the host's until it hands them over" "$log" || { echo "EL$el: XNU did not start with pages of its memory missing"; bad=1; }
    grep -q "^INIT: /sys/module/fki/parameters/held_mb = 0\$" "$log" || { echo "EL$el: Linux did not have all its memory back after the run"; bad=1; }
    grep -q "XnuBalloon: lends the host what it asks for" "$log" || { echo "EL$el: no balloon"; bad=1; }
    grep -qx "INIT: balloon lent and back = 0" "$log" || { echo "EL$el: XNU did not come to have its memory, or did not lend it"; grep XnuBalloon "$log" || true; bad=1; }
    ! grep -qE 'BUG:|WARNING:|Bad page' "$log" || { echo "EL$el: the kernel warned"; grep -m3 -A8 -E 'BUG:|WARNING:|Bad page' "$log"; bad=1; }
    grep -E '^INIT: (.*_mb|balloon .*|pages .*) = |fki: xnu: DRAM|linux64: .* pages|XnuBalloon' "$log" | sed "s/^INIT: //; s/^/  EL$el /"
  fi
  if [ $MEMORY = suspend ]; then
    grep -qx "INIT: suspends with XNU running = 2" "$log" || { echo "EL$el: XNU did not go through two suspends"; bad=1; }
    # each sleep as XNU's kernel measured it, and the 60 s of launchd's: all of them awake, and the sleeps on the wall clock
    slept=$(sed -nE 's/.*linux64: awake again: the host slept ([0-9]+) ms.*/\1/p' "$log" | awk '$1 >= 2000 { n++; s += $1 } END { if (n == 2) print s }')
    awake=$(sed -nE 's/.*EL0HELLO: ms awake: ([0-9]+).*/\1/p' "$log"); wall=$(sed -nE 's/.*EL0HELLO: ms on the wall clock: ([0-9]+).*/\1/p' "$log")
    if [ -n "$slept" ] && [ "${awake:-0}" -ge 60000 ] && [ "$awake" -lt 65000 ] &&
       [ $((wall - awake - slept)) -ge -100 ] && [ $((wall - awake - slept)) -le 100 ]; then
      echo "EL$el: XNU's clocks over two suspends: ok"
    else
      echo "EL$el: XNU's clocks over two suspends: wrong"; bad=1
    fi
    echo "  EL$el slept ${slept:-?} ms, launchd's wait ${awake:-?} ms awake and ${wall:-?} ms on the wall clock"
    grep -E 'awake again|foreign kernel|PM: suspend|suspends with XNU' "$log" | sed "s/^/  EL$el /" || true
    ! grep -qE 'BUG:|WARNING:|Bad page|Kernel panic|panic\(cpu' "$log" || { echo "EL$el: a kernel warned"; grep -m3 -A20 -E 'BUG:|WARNING:|Bad page|Kernel panic|panic\(cpu' "$log"; bad=1; }
  fi
  if [ $MEMORY = crash ]; then
    for c in "${CRASHES[@]}"; do
      if grep -qE "^INIT: every CPU is Linux's after $c = 0([^0-9]|\$)" "$log" && grep -qE "^INIT: xnu.ko unloaded after $c = 0([^0-9]|\$)" "$log"; then
        echo "EL$el $CPUS CPU(s): XNU gone wrong ($c), Linux goes on: ok"
      else
        echo "EL$el $CPUS CPU(s): XNU gone wrong ($c), Linux goes on: NO"; bad=1
      fi
    done
    n=$(grep -c "^INIT: /sys/module/fki/parameters/held_mb = 0\$" "$log" || true)
    [ "$n" = $((${#CRASHES[@]} + 1)) ] || { echo "EL$el: Linux had all its memory back after $n runs, not $((${#CRASHES[@]} + 1))"; bad=1; }
    n=$(grep -c "xnu: crash= was written" "$log" || true)
    [ "$n" = ${#CRASHES[@]} ] || { echo "EL$el: XNU went wrong $n times, not ${#CRASHES[@]}"; bad=1; }
    n=$(grep -c "xnu: XNU did not give a CPU back and was cut off" "$log" || true)
    [ "$n" -ge 3 ] || { echo "EL$el: XNU was cut off $n times, not for each hang (hang, wfe, vectors)"; bad=1; }
    grep -E 'crash=|foreign kernel|cut off|xnu: XNU (panic|took)|XNU CPU|did not leave' "$log" | sed "s/^/  EL$el /" || true
    ! grep -qE 'BUG:|WARNING:|Bad page|Kernel panic|rcu: INFO' "$log" || { echo "EL$el: Linux warned"; grep -m3 -A20 -E 'BUG:|WARNING:|Bad page|Kernel panic|rcu: INFO' "$log"; bad=1; }
  else
    ! grep -E "foreign kernel for|cut off" "$log" || { echo "EL$el: a run that was well was cut off"; bad=1; }
  fi
  grep -E "^fki: xnu: monitor" "$log" | tail -1 | grep -oE "el0exc=[0-9]+ kfaults=[0-9]+" | sed "s/^/  EL$el /" || true
  ! grep -q 'Internal error: Oops' "$log" || { echo "EL$el: kernel oops"; grep -A20 'Internal error: Oops' "$log" | head -30; bad=1; }
done
exit $bad
