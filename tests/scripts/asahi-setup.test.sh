#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Setting up the hosted system on an Asahi host, with stand-ins for the host (dnf, rpm, the modules' installer, the linker,
# make): tools/asahi/xnulinux setup from what tools/asahi/mac/prepare.sh made, tools/asahi/host/boot-once.sh's memory area
# and boot entry, and which modules tools/asahi/host/modules.sh takes.
. "$(dirname "$0")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "skipped: a Linux host's scripts (GNU tar and df)"; exit 0; }
sandbox_repo tools/asahi tools/dkms xnu-patches/include
P=$T/repo; X=$P/tools/asahi/xnulinux; export XNUVM=$T/xnuvm DT=$T/dt; H=$XNUVM/host
mkdir -p "$DT" "$T/usr"; printf 'apple,j414s\0apple,t6020\0' > "$DT/compatible"
echo 7.3.4+16k > "$T/kernel"; echo "7.3.4+16k 7.4.1+16k" > "$T/dkms-has"
stub uname <<'EOF'
case $1 in -r) cat "$T/kernel" ;; -m) echo aarch64 ;; -s) echo Linux ;; esac
EOF
stub getconf <<< 'echo 16384'
stub df <<'EOF'
printf 'Avail\n 90G\n'
EOF
stub id <<< 'echo 0'
stub sudo <<'EOF'
case $1 in ln|--preserve-env*) ;; *) exec "$@" ;; esac
EOF
stub rpm <<'EOF'
case $1 in -qf) echo kernel-16k-core-7.3.4-0.hs100.el10.aarch64 ;; -q) exit 1 ;; esac
EOF
stub dnf <<< ':'
stub pkg-config <<< ':'
stub make <<< ':'
stub install <<< 'touch "${!#}"; chmod +x "${!#}"'
# modinfo [-k KERNEL] -n NAME: DKMS's; -F vermagic FILE: what the file says, its own first line or DKMS's kernel
stub modinfo <<'EOF'
k=$(cat "$T/kernel"); [ "$1" != -k ] || { k=$2; shift 2; }
case $1 in
  -n) case " $(cat "$T/dkms-has") " in *" $k "*) echo "/lib/modules/$k/extra/$2.ko.xz" ;; *) exit 1 ;; esac ;;
  -F) case $3 in /lib/modules/*) echo "$(cut -d/ -f4 <<< "$3") SMP" ;; *) cat "$3" ;; esac ;;
esac
EOF
echo 'echo "dkms-install" >> "$T/calls"' > "$P/tools/dkms/install.sh"
echo 'echo "link $1" >> "$T/calls"; echo "kc of $(cat "$2")" > "$3"' > "$P/scripts/apple-kc/link.sh"
mkdir -p "$P/tools/dgx-spark/gpu"; echo 'echo "virgl $PREFIX" >> "$T/calls"' > "$P/tools/dgx-spark/gpu/build-virglrenderer.sh"
export T
ABI=$(awk '$2 == "LINUX64_ABI_VERSION" { print $3 }' "$P/xnu-patches/include/linux64_abi.h")
kit() { mkdir -p "$T/kit-$1"; printf '{"page_size": %s, "linux64_abi": %s}' "$2" "$3" > "$T/kit-$1/kit.json"; }
kit 16k 16384 "$ABI"; kit 4k 4096 "$ABI"; kit old 16384 $((ABI - 1))
# what the Mac made
M=$T/mac; mkdir "$M" "$T/d"; python3 -c 'import sys; f = open(sys.argv[1], "wb"); f.write(b"disk"); f.seek(64 << 20); f.write(b"end")' "$T/d/mac.img"
tar -C "$T/d" -cSf "$M/mac.tar" mac.img; echo MACOS=27.3 > "$M/mac.conf"; echo trust > "$M/trustcache.bin"; echo apple > "$M/kernelcache"
sums() { ( cd "$M" && sha256sum mac.tar mac.conf trustcache.bin kernelcache > SHA256SUMS ); }; sums
setup() { : > "$T/calls"; /bin/bash "$X" setup "$@" > "$T/out" 2>&1; }
says() { grep -q -- "$1" "$T/out"; }

setup; s=$?
check 'setup with no disk yet: says what to run on the Mac' eval '[ $s != 0 ] && says "mac/prepare.sh"'
echo damaged >> "$M/mac.tar"; setup --from "$M" --kit "$T/kit-16k"; s=$?
check 'a damaged disk is refused, and no disk is left' eval '[ $s != 0 ] && says "mac.tar is damaged" && [ ! -e "$XNUVM/mac.img" ]'
sums; mv "$M/SHA256SUMS" "$T/sums"; setup --from "$M" --kit "$T/kit-16k"; s=$?
check 'a directory that is not whole is refused' eval '[ $s != 0 ] && says "not whole"'
mv "$T/sums" "$M/SHA256SUMS"
setup --from "$M" --kit "$T/kit-4k"; s=$?
check 'a kit for 4K pages is refused' eval '[ $s != 0 ] && says "4096 bytes, not 16384"'
setup --kit "$T/kit-old"; s=$?
check 'a kit of another interface version is refused' eval '[ $s != 0 ] && says "one revision"'
setup --kit "$T/kit-16k"; s=$?
check 'run again with the right kit, it goes on' [ $s = 0 ]
check '... the disk as it was, with its holes' eval 'cmp "$T/d/mac.img" "$XNUVM/mac.img" && [ "$(du -k "$XNUVM/mac.img" | cut -f1)" -lt 9000 ]'
check '... the trust cache and the collection where run.sh reads them' eval '[ "$(cat "$H/fw/xnu/trustcache-mac.bin")" = trust ] && [ "$(cat "$H/fw/xnu/kc.bin")" = "kc of apple" ]'
check '... the headers of the running kernel, and DKMS, asked of dnf' called '^dnf install -y kernel-16k-devel-7.3.4-0.hs100.el10.aarch64 dkms '
check '... the modules through DKMS, the scripts linked' eval 'called "^dkms-install$" && [ "$(readlink "$H/run.sh")" = "$P/tools/asahi/host/run.sh" ]'
echo mine > "$H/fw/xnu/kc.bin"; echo files >> "$XNUVM/mac.img"; before=$(cksum < "$XNUVM/mac.img")
setup; s=$?
check 'setup again: the disk and the collection stay' eval '[ $s = 0 ] && not called "^link " && [ "$(cat "$H/fw/xnu/kc.bin")" = mine ] && [ "$(cksum < "$XNUVM/mac.img")" = "$before" ]'
setup --from "$M"; s=$?
check 'a disk that is there is never written over' eval '[ $s != 0 ] && says "move it away" && [ "$(cksum < "$XNUVM/mac.img")" = "$before" ]'
status() { /bin/bash "$X" status > "$T/out" 2>&1; }
status; check '... and nothing said against it by status' eval '! says "interface version"'
echo 1 > "$H/fw/xnu/kc.abi"; status; check 'status: a collection for another xnu.ko' says "missing  a kc.bin .*version $ABI; it is 1"
rm "$H/fw/xnu/kc.abi"; status; check '... one linked by hand: which version it has to be' says "linked by hand.*version $ABI only"
echo 1 > "$H/fw/xnu/kc.abi"; setup --kit "$T/kit-16k"
check 'a collection for another xnu.ko is linked again' eval 'called "^link " && [ "$(cat "$H/fw/xnu/kc.abi")" = "$ABI" ]'

# ---- modules.sh
. "$P/tools/asahi/host/modules.sh"
find_modules "$H" > "$T/out"
check 'the modules: DKMS'"'"'s where the run'"'"'s directory has none' [ "$XNU_KO" = /lib/modules/7.3.4+16k/extra/xnu.ko.xz ]
echo '7.3.4+16k SMP' | tee "$H/fki.ko" > "$H/xnu.ko"; find_modules "$H" > "$T/out"
check '... built by hand for this kernel: those' [ "$FKI_KO $XNU_KO" = "$H/fki.ko $H/xnu.ko" ]
echo 7.4.1+16k > "$T/kernel"; find_modules "$H" > "$T/out"
check '... after a kernel update: DKMS'"'"'s for the new one, both of them' eval '[ "$FKI_KO" = /lib/modules/7.4.1+16k/extra/fki.ko.xz ] && [ "$XNU_KO" = /lib/modules/7.4.1+16k/extra/xnu.ko.xz ] && says "not used"'
echo 7.5.0+16k > "$T/kernel"; find_modules "$H" > "$T/out" 2>&1; s=$?
check '... for a kernel that has none: says how to build them' eval '[ $s != 0 ] && says tools/dkms/install.sh'

# load_fki: what is loaded is a directory with fki.ko's parameters; insmod gives it the reservation it is asked for, from
# the attempt on that $T/gets says
export SYSMOD=$T/sysmod SYSVM=$T/sysvm; mkdir "$SYSMOD" "$SYSVM"; FP=$SYSMOD/fki/parameters
stub insmod <<'EOF'
p=$SYSMOD/fki/parameters; mkdir -p "$p"; echo 0 | tee "$p/reserved_mb" "$p/lent_mb" > "$p/carve_mb"; echo built > "$SYSMOD/fki/srcversion"
n=$(cat "$T/gets"); echo $((n - 1)) > "$T/gets"
for a in "${@:2}"; do
  case $a in
    cpu_list=*) echo "${a#*=}" > "$p/cpu_list" ;;
    reserve_mb=*) [ "$n" -gt 1 ] || echo "${a#*=}" | tee "$p/lent_mb" > "$p/reserved_mb" ;;
    carve_mb=*) echo "${a#*=}" > "$p/carve_mb" ;;
  esac
done
EOF
stub rmmod <<< 'rm -r "$SYSMOD/$1"'
for c in pkill sync sleep; do stub $c <<< ':'; done; stub pgrep <<< 'exit 1'
stub modinfo <<< 'echo built'
FKI_KO=$T/fki.ko
load() { : > "$T/calls"; echo "$1" > "$T/gets"; load_fki "$2" "$3" > "$T/out" 2>&1; }
load 1 0,1 reserve_mb=5888; s=$?
check 'fki.ko loaded with its reservation, the page cache out first' eval '[ $s = 0 ] && called "^insmod $T/fki.ko cpu_list=0,1 reserve_mb=5888$" && [ "$(cat "$SYSVM/drop_caches")" = 3 ]'
load 1 4,5 reserve_mb=5888; s=$?
check '... there already, as from the boot: kept, with this run'"'"'s CPUs' eval '[ $s = 0 ] && not called "^(ins|rm)mod" && [ "$(cat "$FP/cpu_list")" = 4,5 ]'
load 1 4,5 ""; s=$?
check '... not where no reservation is wanted' eval '[ $s = 0 ] && called "^rmmod fki" && [ "$(cat "$FP/reserved_mb")" = 0 ]'
load 1 4,5 reserve_mb=5888; s=$?
check '... nor one without it where it is' eval '[ $s = 0 ] && called "^rmmod fki" && [ "$(cat "$FP/reserved_mb")" = 5888 ]'
echo another > "$SYSMOD/fki/srcversion"; load 1 4,5 reserve_mb=5888; s=$?
check '... nor one of another build' eval '[ $s = 0 ] && called "^rmmod fki" && called "^insmod "'
load 1 4,5 "carve_base=0x10182000000 carve_mb=6816"; s=$?
check '... nor one without the carve-out' eval '[ $s = 0 ] && called "^rmmod fki" && called "^insmod .* carve_base=0x10182000000 carve_mb=6816$"'
rm -r "$SYSMOD/fki"; load 3 0 reserve_mb=5888; s=$?
check 'the area not free at first: tried again' eval '[ $s = 0 ] && says "try 2: fki.ko did not get its 5888 MiB" && [ "$(cat "$FP/reserved_mb")" = 5888 ]'
rm -r "$SYSMOD/fki"; load 9 0 reserve_mb=5888; s=$?
check '... five times, and then said, with nothing left loaded' eval '[ $s != 0 ] && says "a smaller RESERVE_MB" && [ ! -e "$SYSMOD/fki" ]'
rm "$T/bin/sleep" "$T/bin/pkill" "$T/bin/pgrep"
# modinfo -k KERNEL -n NAME, -n NAME: DKMS's
stub modinfo <<'EOF'
k=$(cat "$T/kernel"); [ "$1" != -k ] || { k=$2; shift 2; }
case " $(cat "$T/dkms-has") " in *" $k "*) echo "/lib/modules/$k/extra/$2.ko.xz" ;; *) exit 1 ;; esac
EOF

# ---- boot-once.sh
B=$P/tools/asahi/host/boot-once.sh; export ENTRIES=$T/entries IOMEM=$T/iomem ALWAYS=$T/always UNIT=$T/xnulinux-fki.service NM=$T/nm; mkdir "$ENTRIES" "$NM"
stub systemctl <<< ':'; stub modprobe <<< ':'
iomem() { printf '%s : System RAM\n  10000000-1fffffff : Kernel code\n' "$@" > "$IOMEM"; }
args() { /bin/bash "$B" args > "$T/out" 2>&1; }
iomem 10007b44000-1033dbfffff 1033ddc8000-103d6807fff; args
check 'the area on a 16 GB M1 Pro, where it has run' [ "$(cat "$T/out")" = 'cma=6G@0x10180000000 nokaslr' ]
iomem 10007b44000-107cdbfffff; args
check '... on a 32 GB M2 Pro: 75%' [ "$(cat "$T/out")" = 'cma=23G@0x10180000000 nokaslr' ]
CMA_PERCENT=50 args; check '... CMA_PERCENT=50' [ "$(cat "$T/out")" = 'cma=15G@0x10180000000 nokaslr' ]
CMA_PERCENT=90 args; check '... =90: what the boot loader needs at the top of RAM stays out' [ "$(cat "$T/out")" = 'cma=23G@0x10180000000 nokaslr' ]
CMA_PERCENT=3/4 args; s=$?; check '... =3/4: refused' eval '[ $s != 0 ] && says "CMA_PERCENT=3/4: 1 to 90"'
iomem 805d1c000-bcdbfffff; args
check '... on a 16 GB M1, whose RAM starts elsewhere' [ "$(cat "$T/out")" = 'cma=7G@0x980000000 nokaslr' ]
iomem 805d1c000-9cdbfffff; args; s=$?
check '... on 8 GB: refused' eval '[ $s != 0 ] && says "16 or more"'
iomem 10007b44000-1020fffffff 10210000000-103d6807fff; args; s=$?
check '... where that memory is not in one piece: refused' eval '[ $s != 0 ] && says "in one piece"'
iomem 10007b44000-107cdbfffff
stub grub2-editenv <<'EOF'
[ "$2" != list ] || echo saved_entry=id-7.4.1+16k
EOF
stub grubby <<< ':'
printf 'title CentOS\nversion 7.4.1+16k\nlinux /vmlinuz\noptions root=x ro\n' > "$ENTRIES/id-7.4.1+16k.conf"; : > "$ENTRIES/id-7.3.4+16k-xnulinux.conf"
echo 7.3.4+16k > "$T/kernel"; : > "$T/calls"; /bin/bash "$B" > "$T/out" 2>&1; s=$?
check 'the entry for an updated kernel, not booted yet, whose modules DKMS has' eval '[ $s = 0 ] && grep -qx "options root=x ro cma=23G@0x10180000000 nokaslr" "$ENTRIES/id-7.4.1+16k-xnulinux.conf" && called "^grub2-editenv - set next_entry=id-7.4.1.16k-xnulinux"'
check '... in place of the earlier kernel'"'"'s, the default one untouched' eval '[ ! -e "$ENTRIES/id-7.3.4+16k-xnulinux.conf" ] && grep -qx "options root=x ro" "$ENTRIES/id-7.4.1+16k.conf"'
check '... and fki.ko loaded early in a boot with that area, and in no other' eval 'grep -qx "ConditionKernelCommandLine=cma=23G@0x10180000000" "$UNIT" && grep -q "^ExecStart=.*modprobe fki reserve_mb=23296$" "$UNIT" && called "^systemctl enable -q xnulinux-fki.service" && grep -q xnu0 "$NM/xnulinux.conf"'
echo 7.3.4+16k > "$T/dkms-has"; /bin/bash "$B" > "$T/out" 2>&1; s=$?
check '... one without modules: refused' eval '[ $s != 0 ] && says "has no fki.ko"'
/bin/bash "$B" always > "$T/out" 2>&1
check 'always: every kernel' called '^grubby --update-kernel=ALL --args=cma=23G@0x10180000000 nokaslr'
/bin/bash "$B" remove > "$T/out" 2>&1
check '... and taken away again' eval 'called "^grubby --update-kernel=ALL --remove-args=cma=23G@0x10180000000 nokaslr" && [ ! -e "$ALWAYS" ] && [ "$(ls "$ENTRIES")" = id-7.4.1+16k.conf ]'
check '... the unit too' eval 'called "^systemctl disable -q xnulinux-fki.service" && [ ! -e "$UNIT" ] && [ ! -e "$NM/xnulinux.conf" ]'
ARGS="mem=6G nokaslr" /bin/bash "$B" always > "$T/out" 2>&1; s=$?
check 'mem= in place of cma=: no fki.ko at boot' eval '[ $s = 0 ] && [ ! -e "$UNIT" ]'
finish
