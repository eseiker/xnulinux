#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Setting up the hosted system on a host, with stand-ins for the host (dnf, rpm, the modules' installer, the linker,
# make): tools/xnulinux setup from what tools/asahi/mac/prepare.sh made, tools/asahi/host/boot-once.sh's memory area
# and boot entry, and which modules tools/asahi/host/modules.sh takes.
. "$(dirname "$0")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "skipped: a Linux host's scripts (GNU tar and df)"; exit 0; }
sandbox_repo tools/asahi tools/xnulinux tools/setup tools/dkms tools/bootc xnu-patches/include
P=$T/repo; X=$P/tools/xnulinux; export XNUVM=$T/xnuvm DT=$T/dt CMDLINE=$T/cmdline OSTREE=$T/none VARMOD=$T/varmod EFIVARS=$T/efivars HOST_ETC=$T/etc CPUINFO=$T/cpuinfo MODULES=$T/modules GRUBS="$T/grub-none $T/grub"; H=$XNUVM/host
mkdir -p "$DT" "$T/usr" "$HOST_ETC/yum.repos.d"; echo "Features : fp asimd paca pacg" > "$CPUINFO"
os() { printf "%s\n" "$@" > "$HOST_ETC/os-release"; }; os ID=centos 'ID_LIKE="rhel fedora"' VERSION_ID=10
 echo "root=x ro" > "$CMDLINE"; printf 'apple,j414s\0apple,t6020\0' > "$DT/compatible"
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
case $1 in ln|--preserve-env*) ;; *) exec env "$@" ;; esac
EOF
stub rpm <<'EOF'
exit 1
EOF
stub dnf <<< ':'
stub pkg-config <<< ':'
stub make <<< ':'
stub ldd <<< ':'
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
mkdir -p "$P/tools/dgx-spark/gpu"; echo 'echo "virgl $PREFIX" >> "$T/calls"; mkdir -p "$PREFIX/lib"; : > "$PREFIX/lib/libvirglrenderer.so"' > "$P/tools/dgx-spark/gpu/build-virglrenderer.sh"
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
check '... the headers of the running kernel, and DKMS, asked of dnf' called '^dnf install -y kernel-16k-devel-7.3.4 dkms gcc '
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

mkdir -p "$VARMOD/7.5.0+16k"; echo '7.5.0+16k SMP' | tee "$VARMOD/7.5.0+16k/fki.ko" > "$VARMOD/7.5.0+16k/xnu.ko"; find_modules "$H" > "$T/out"
check '... built into /var/lib/xnulinux (tools/bootc): those' [ "$FKI_KO $XNU_KO" = "$VARMOD/7.5.0+16k/fki.ko $VARMOD/7.5.0+16k/xnu.ko" ]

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
rm "$ALWAYS"

# ... on a bootc system: tools/setup/entries.sh's (boot-entries.test.sh)
echo 'echo "entries $*" >> "$T/calls"' > "$P/tools/setup/entries.sh"; echo "composefs=abc rw" > "$CMDLINE"
mkdir -p "$VARMOD/7.3.4+16k"; : > "$VARMOD/7.3.4+16k/fki.ko"
boot() { : > "$T/calls"; /bin/bash "$B" "$@" > "$T/out" 2>&1; }
boot; s=$?; check 'a bootc system: its entries, wherever they are' eval '[ $s = 0 ] && called "^entries once cma=23G@0x10180000000 nokaslr$" && not called "^grub"'
check '... fki.ko from /var/lib/xnulinux, once that is mounted and has one for the kernel' eval 'grep -q "^ExecStart=.*insmod $VARMOD/%v/fki.ko reserve_mb=23296$" "$UNIT" && grep -qx "RequiresMountsFor=$VARMOD" "$UNIT" && grep -qx "ConditionPathExists=$VARMOD/%v/fki.ko" "$UNIT" && not grep -q local-fs-pre "$UNIT"'
boot remove; check '... and taken away again' eval 'called "^entries remove$" && [ ! -e "$UNIT" ] && not called "^grub"'
echo "root=x ro" > "$CMDLINE"; mkdir "$EFIVARS"; printf '\6\0\0\0\177\0\0\0\0\0\0\0' > "$EFIVARS/LoaderFeatures-x"
boot always; check 'systemd-boot, on a system of packages: the same way' called '^entries always cma=23G@0x10180000000 nokaslr$'
rm -r "$EFIVARS"; echo "composefs=abc rw" > "$CMDLINE"

# ... on a machine that is no Mac
printf 'nvidia,dgx\0' > "$DT/compatible"; iomem 40000000-43fffffff; args
check 'the area on another machine: where Linux finds the room, above 4 GiB' [ "$(cat "$T/out")" = 'cma=11G@0x100000000-0x440000000 nokaslr' ]
iomem 40000000-1ffffffff 210000000-2ffffffff 310000000-43fffffff; args; s=$?
check '... no 6 GiB in one piece: refused' eval '[ $s != 0 ] && says "in one piece above 4 GiB"'
iomem 40000000-43fffffff; echo "BOOT_IMAGE=/vmlinuz root=x ro" > "$CMDLINE"; rm "$T/bin/grubby"; echo 'echo "grub $*" >> "$T/calls"' > "$P/tools/setup/grub.sh"
NOGRUBBY=$T/nogrubby; mkdir "$NOGRUBBY"; for f in /bin/* /usr/bin/* /usr/sbin/*; do case $f in */grubby) ;; *) ln -sf "$f" "$NOGRUBBY/" ;; esac; done
PATH=$T/bin:$NOGRUBBY boot; s=$?
check 'a boot loader that is not known: what to add to the command line' eval '[ $s != 0 ] && says "by hand: cma=11G@0x100000000-0x440000000 nokaslr"'
mkdir "$T/grub"; : > "$T/grub/grub.cfg"; PATH=$T/bin:$NOGRUBBY boot; s=$?	# (one of its two directories is there)
check 'the GRUB of a distribution without grubby: its own way' eval '[ $s = 0 ] && called "^grub once cma=11G@0x100000000-0x440000000 nokaslr$" && grep -q "reserve_mb=11008$" "$UNIT"'
PATH=$T/bin:$NOGRUBBY boot remove; check '... and taken away again' eval 'called "^grub remove$" && [ ! -e "$UNIT" ]'
echo 'ExecStart=/usr/sbin/insmod fki.ko carve_base=0x200000000 carve_mb=8156' > "$UNIT"; PATH=$T/bin:$NOGRUBBY boot; s=$?
check 'a machine scripts/vm-install-fki-service.sh has set up: left as it is' eval '[ $s != 0 ] && says "vm-install-fki-service.sh" && not called "^grub"'
rm "$UNIT"; printf 'apple,j414s\0apple,t6020\0' > "$DT/compatible"; echo "composefs=abc rw" > "$CMDLINE"

# ---- setup there: nothing is installed, and what compiles is a container
export HOME=$T/home
echo 'echo "bootc-install $KDIR" >> "$T/calls"' > "$P/tools/bootc/install.sh"
stub modinfo <<< 'exit 1'; stub test <<< 'exit 1'
# (this machine's commands but for podman and docker)
mkdir "$T/tools"; for f in /bin/* /usr/bin/*; do case $f in */podman|*/docker) ;; *) ln -sf "$f" "$T/tools/" ;; esac; done
PATH=$T/bin:$T/tools setup; s=$?
check 'setup on an image without podman and docker: says so' eval '[ $s != 0 ] && says "needs podman or docker"'
stub docker <<< '[ "$1" != info ] || echo "[name=seccomp]"'; stub id <<< 'case $1 in -u) echo 1000 ;; -g) echo 1001 ;; esac'
PATH=$T/bin:$T/tools setup; s=$?
check '... with docker alone: that, and what it makes is the user'"'"'s' eval '[ $s = 0 ] && called "^docker run .*quay.io/centos/centos:stream10 " && called " 1000:1001$"'
stub docker <<< '[ "$1" != info ] || echo "[name=seccomp name=rootless]"'; PATH=$T/bin:$T/tools setup
check '... whose daemon is the user'"'"'s own: as podman' eval 'called "^docker run " && not called "1000:1001"'
stub id <<< 'echo 0'
stub podman <<< ':'
KDIR=$T/k16 setup; s=$?
check 'setup on an image: no dnf, no DKMS, the modules through tools/bootc' eval '[ $s = 0 ] && not called "^dnf|^dkms-install" && called "^bootc-install $T/k16$"'
check '... the GPU bridge in a container of the same distribution' eval 'called "^podman run .*-v $XNUVM:$XNUVM -v $P:$P .*quay.io/centos/centos:stream10 " && called " gpu  bash .*/build-gpu.sh"'
check '... the command in the user'"'"'s directory where /usr/local is read-only' [ "$(readlink "$HOME/.local/bin/xnulinux")" = "$X" ]
stub ldd <<< 'echo "	libepoxy.so.0 => not found"'; setup; s=$?
check '... a library the image lacks is named' eval '[ $s != 0 ] && says "libepoxy.so.0"'
# ---- setup on other distributions, with packages
echo "root=x ro" > "$CMDLINE"; stub ldd <<< ':'; stub getconf <<< 'echo 4096'; echo 6.17.0-9-generic > "$T/kernel"
stub dpkg-query <<'EOF'
case $3 in *db:*) [ "$4" != make ] || echo installed ;; *) echo "linux-image-6.17.0-9-generic "; echo "linux-image-generic linux-image-6.17.0-9-generic, linux-firmware" ;; esac
EOF
stub apt-get <<< ':'; stub zypper <<< ':'
stub pacman <<< 'case $1 in -Qqo) echo linux-asahi ;; -T) exit 1 ;; esac'
os ID=ubuntu ID_LIKE=debian 'VERSION_ID="24.04"'; setup --kit "$T/kit-4k"; s=$?
check 'Ubuntu, 4K pages: a kit for those, and apt' eval '[ $s = 0 ] && called "^link $T/kit-4k$" && called "^apt-get install -y -qq linux-headers-6.17.0-9-generic linux-headers-generic dkms gcc g.. patch .*gir1.2-gtk-4.0$"'
setup --kit "$T/kit-16k"; s=$?; check '... and one for 16K pages refused' eval '[ $s != 0 ] && says "16384 bytes, not 4096"'
os ID=arch; setup; s=$?; check 'Arch: pacman, the headers of the package the kernel is from' eval '[ $s = 0 ] && called "^pacman -S --needed --noconfirm linux-asahi-headers dkms gcc "'
echo 6.17.0-1-default > "$T/kernel"; os ID=opensuse-tumbleweed 'ID_LIKE="opensuse suse"'; setup; s=$?
check 'openSUSE: zypper' eval '[ $s = 0 ] && called "^zypper --non-interactive install kernel-default-devel dkms gcc "'
os ID=gentoo; stub dkms <<< ':'; stub pkg-config <<< '[ "$2" != gbm ]'; setup; s=$?
check 'another: what is missing, by name' eval '[ $s != 0 ] && says "does not know.*development files of gbm.*headers of the kernel 6.17.0-1-default" && not says "files of libdrm"'
echo "Features : fp asimd" > "$CPUINFO"; setup; s=$?; check 'a CPU without pointer authentication: refused' eval '[ $s != 0 ] && says FEAT_PAuth'
finish
