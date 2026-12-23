#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/bootc/install.sh, fki.ko and xnu.ko on a Linux whose /usr is an image's, with stand-ins for podman (which "builds"
# them), modinfo and systemctl.
. "$(dirname "$0")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "skipped: a Linux host's scripts"; exit 0; }
sandbox_repo tools/bootc tools/setup tools/dkms fki-ko xnu-ko xnu-patches/include LICENSES
P=$T/repo; export T VAR=$T/var/xnulinux MODULES=$T/modules UNITS=$T/units HOST_ETC=$T/etc; M=$VAR/modules
mkdir -p "$UNITS" "$MODULES" "$HOST_ETC/yum.repos.d"; echo 'ID=centos VERSION_ID=10' > "$HOST_ETC/os-release"
echo 7.3.4-1.el10.aarch64+16k > "$T/kernel"; echo builds > "$T/how"
stub uname <<< 'cat "$T/kernel"'
stub id <<< 'echo 0'
stub systemctl <<< ':'
stub modinfo <<< 'cat "$3"'
stub selinuxenabled <<< 'exit 0'; stub chcon <<< ':'
stub gcc <<< ':'; stub make <<< 'exit 9'
stub podman <<'EOF'
[ "$(cat "$T/how")" = builds ] || { echo "error: broken" >&2; exit 1; }
for a; do case $a in "$VAR"/build.*) W=${a%%:*} ;; esac; done
for m in fki xnu; do echo "$(cat "$T/kernel") SMP" > "$W/$m-ko/$m.ko"; done
EOF
inst() { : > "$T/calls"; /bin/bash "$P/tools/bootc/install.sh" "$@" > "$T/out" 2>&1; }
says() { grep -q -- "$1" "$T/out"; }
A=7.3.4-1.el10.aarch64+16k B=7.4.1-1.el10.aarch64+16k

inst; s=$?
check 'the modules, in /var' eval '[ $s = 0 ] && [ -s "$M/$A/fki.ko" ] && [ -s "$M/$A/xnu.ko" ]'
check '... built in a container of the distribution, with the kernel'"'"'s own headers' eval 'called "^podman run .* quay.io/centos/centos:stream10 " && called " modules 7.3.4-1.el10.aarch64.16k for k in /usr/src/kernels/7.3.4-1.el10.aarch64.16k "'
check '... with this system'"'"'s repositories' called "^podman run .*-v $HOST_ETC/yum.repos.d:/host-etc/yum.repos.d:ro "
check '... of a type a unit may load' called '^chcon -R -t modules_object_t '
check '... and a unit for the kernels after it' eval 'called "^systemctl enable -q xnulinux-modules.service" && grep -qxF "ConditionPathExists=!$M/%v/version" "$UNITS/xnulinux-modules.service"'
check '... nothing else left' eval '[ -z "$(ls -d "$VAR"/build.* "$VAR"/src.* 2>/dev/null)" ]'
inst; s=$?
check 'again: nothing to do' eval '[ $s = 0 ] && says "are there" && not called "^podman"'
echo $B > "$T/kernel"; : > "$T/calls"; /bin/bash "$VAR/install.sh" build > "$T/out" 2>&1; s=$?
check 'the unit, on another kernel: built for that one too, without the checkout' eval '[ $s = 0 ] && [ -s "$M/$B/xnu.ko" ] && [ -s "$M/$A/xnu.ko" ]'
echo '/* changed */' >> "$P/xnu-ko/xnu_main.c"; echo breaks > "$T/how"; before=$(cat "$VAR/src/version")
inst; s=$?
check 'a source that does not build: what was there stays' eval '[ $s != 0 ] && says "stays" && [ "$(cat "$VAR/src/version")" = "$before" ] && [ "$(cat "$M/$B/version")" = "$before" ] && [ -z "$(ls -d "$VAR"/build.* "$VAR"/src.* 2>/dev/null)" ]'
echo builds > "$T/how"; inst; s=$?
check '... one that does: in its place, and the other kernel'"'"'s left to its next boot' eval '[ $s = 0 ] && [ "$(cat "$M/$B/version")" != "$before" ] && [ ! -e "$M/$A" ]'
mkdir -p "$T/k16"; : > "$T/k16/Makefile"; echo $A > "$T/kernel"
KDIR=$T/none inst; s=$?; check 'KDIR without headers: refused' eval '[ $s != 0 ] && says "no kernel headers there"'
# (this machine's commands but for a compiler)
rm "$T/bin/gcc"; mkdir "$T/tools"; for f in /bin/* /usr/bin/*; do case $f in */gcc) ;; *) ln -sf "$f" "$T/tools/" ;; esac; done
PATH=$T/bin:$T/tools KDIR=$T/k16 inst; s=$?
check 'headers that are here, and no compiler: a container with them, and no package of them' eval '[ $s = 0 ] && called "^podman run .*-v $T/k16:$T/k16:ro " && called " modules  make "'
sed -i 's/centos/gentoo/' "$HOST_ETC/os-release"; echo 7.5.0+16k > "$T/kernel"; inst; s=$?
check 'a distribution without a known image: says how to name one, and nothing of headers' eval '[ $s != 0 ] && says "BUILD_IMAGE=" && ! says KDIR='
BUILD_IMAGE=example.com/gentoo:1 inst; s=$?
check '... which it takes, and the unit after it' eval '[ $s = 0 ] && called "^podman run .* example.com/gentoo:1 " && grep -qx "Environment=BUILD_IMAGE=example.com/gentoo:1" "$UNITS/xnulinux-modules.service"'
echo 'ID="almalinux" VERSION_ID="10"' > "$HOST_ETC/os-release"; echo 7.5.1+16k > "$T/kernel"; inst
check 'AlmaLinux Kitten: its image' called '^podman run .* docker.io/library/almalinux:10-kitten '
echo 'ID="almalinux" VERSION_ID="10.1"' > "$HOST_ETC/os-release"; echo 7.5.2+16k > "$T/kernel"; inst
check 'AlmaLinux: its image' called '^podman run .* docker.io/library/almalinux:10 '
inst remove; check 'remove' eval '[ -z "$(ls "$VAR")" ] && [ ! -e "$UNITS/xnulinux-modules.service" ] && called "^systemctl disable -q xnulinux-modules.service"'
finish
