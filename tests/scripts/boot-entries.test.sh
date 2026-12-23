#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/setup/entries.sh, the kernel's arguments in the boot entries of a system whose /usr is an image's or with
# systemd-boot, and tools/setup/grub.sh, the same in GRUB's generated menu, with stand-ins for grubby, the mounts and the boot
# loaders' tools. The real grubby and a real partition: .github/workflows/bootc.yml; a real GRUB: setup.yml.
. "$(dirname "$0")/lib.sh"
[ "$(uname -s)" = Linux ] || { echo "skipped: a Linux host's scripts"; exit 0; }
sandbox_repo tools/setup
export T VAR=$T/var UNITS=$T/units ALWAYS=$T/always CMDLINE=$T/cmdline OSTREE=$T/none EFIVARS=$T/efivars RUN=$T/run KERNEL_CMDLINE=$T/kernel-cmdline
export BOOTS="$T/boot $T/sysroot/boot"
mkdir -p "$UNITS" "$EFIVARS" "$RUN/composefs" "$T/boot" "$T/sysroot/boot/loader/entries" "$T/part/loader/entries"
stub id <<< 'echo 0'
stub uname <<< 'echo 7.3.4+16k'
stub unshare <<< 'shift; exec "$@"'
stub systemctl <<< ':'
stub bootctl <<< '[ ! -e "$T/readonly" ]'
stub grub2-editenv <<< ':'
stub findmnt <<< ':'
stub lsblk <<< 'printf "/dev/p1 0657fd6d-a4ab-43c4-84e5-0933c84b4f4f\n/dev/p2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B\n"'
stub mount <<< 'case $1 in /dev/p2) rmdir "$2"; ln -s "$T/part" "$2" ;; esac'
stub umount <<< ':'
# as grubby: an argument in place of those with its name, status 0 always
stub grubby <<'EOF'
for a; do case $a in --update-kernel=*) k=${a#*=} ;; --args=*) add=${a#*=} ;; --remove-args=*) del=${a#*=} ;; esac; done
[ ! -e "$T/broken" ] || { echo "grubby is broken"; exit 0; }
i=0; for f in $(ls "$2"/*.conf | sort -Vr); do
  [ "$k" = ALL ] || [ "$k" = $((i++)) ] || grep -qxF "title ${k#TITLE=}" "$f" || continue
  o=$(sed -n 's/^options //p' "$f")
  for a in ${del:-}; do o=$(tr ' ' '\n' <<< "$o" | grep -vxF -- "$a" | xargs); done
  for a in ${add:-}; do o="$(tr ' ' '\n' <<< "$o" | grep -vE "^${a%%=*}(=|\$)" | xargs) $a"; done
  sed -i "s|^options .*|options $o|" "$f"
done
EOF
X=$(printf 'ab%.0s' $(seq 64)) Y=$(printf 'cd%.0s' $(seq 64)); A='movablecore=75% xhci_hcd.quirks=0x80'
entries() {	# entries DIRECTORY: as bootc writes them
  rm -f "$1"/loader/entries/*
  printf 'title CentOS\nversion 2\nsort-key bootc-centos-0\nlinux /b/vmlinuz\ninitrd /b/initrd\noptions root=x composefs=%s rw\n' "$X" > "$1/loader/entries/bootc_centos-2-1.conf"
  printf 'title CentOS\nversion 1\nsort-key bootc-centos-1\nlinux /a/vmlinuz\ninitrd /a/initrd\noptions root=x composefs=%s rw\n' "$Y" > "$1/loader/entries/bootc_centos-1-0.conf"
}
run() { : > "$T/calls"; /bin/bash "$T/repo/tools/setup/entries.sh" "$@" > "$T/out" 2>&1; }
says() { grep -q -- "$1" "$T/out"; }
systemd_boot() { printf '\6\0\0\0\177\0\0\0\0\0\0\0' > "$EFIVARS/LoaderFeatures-x"; }
echo "root=x composefs=$X rw" > "$CMDLINE"

# ---- systemd-boot, its partition not mounted
systemd_boot; P=$T/part/loader/entries; entries "$T/part"; before=$(cat "$P"/bootc_*)
run once "$A"; s=$?
check 'the entries on a partition nothing mounted: found, and one more there' eval '[ $s = 0 ] && grep -qx "options root=x composefs=$X rw $A" "$P/0-xnulinux.conf" && grep -qx "linux /b/vmlinuz" "$P/0-xnulinux.conf"'
check '... for the next boot only' eval 'called "^bootctl set-oneshot 0-xnulinux.conf$" && not called "^grub2-editenv"'
check '... last in the menu, bootc'"'"'s own as they were' eval '[ "$(grep -c ^sort-key "$P/0-xnulinux.conf")" = 1 ] && grep -qx "sort-key zz-xnulinux" "$P/0-xnulinux.conf" && [ "$(cat "$P"/bootc_*)" = "$before" ]'
check '... and a unit that takes it away' eval 'called "^systemctl enable -q xnulinux-boot-once.service" && grep -qx "ExecStart=/bin/bash $VAR/entries.sh done" "$UNITS/xnulinux-boot-once.service"'
: > "$T/calls"; /bin/bash "$VAR/entries.sh" done > "$T/out" 2>&1; s=$?
check '... which does, by itself' eval '[ $s = 0 ] && [ "$(ls "$P" | wc -l)" = 2 ] && called "^systemctl disable -q xnulinux-boot-once.service" && [ ! -e "$UNITS/xnulinux-boot-once.service" ]'
: > "$T/readonly"; run once "$A"; s=$?; rm "$T/readonly"
check 'firmware variables that cannot be written: said, and nothing left' eval '[ $s != 0 ] && says "always. does without" && [ "$(ls "$P" | wc -l)" = 2 ] && [ ! -e "$UNITS/xnulinux-boot-once.service" ]'
run always "$A"; s=$?
check 'always: every entry' eval '[ $s = 0 ] && [ "$(grep -l " $A\$" "$P"/*.conf | wc -l)" = 2 ] && [ "$(cat "$ALWAYS")" = "$A" ]'
run always "movablecore=60%"; check '... another size: in place of the one before' eval '[ "$(grep -h -o "movablecore=[^ ]*" "$P"/*.conf | sort -u)" = "movablecore=60%" ]'
run remove; s=$?; check '... and taken away again' eval '[ $s = 0 ] && [ "$(cat "$P"/bootc_*)" = "$before" ] && [ ! -e "$ALWAYS" ]'
: > "$T/broken"; run always "$A"; s=$?; check 'a grubby that does nothing: said, with its words' eval '[ $s != 0 ] && says "grubby is broken"'
run once "$A"; s=$?; rm "$T/broken" "$ALWAYS"; check '... once: and no entry left' eval '[ $s != 0 ] && [ "$(ls "$P" | wc -l)" = 2 ]'
: > "$RUN/composefs/staged-deployment"; run always "$A"; s=$?; rm "$RUN/composefs/staged-deployment"
check 'an update that waits for the reboot: that first' eval '[ $s != 0 ] && says "reboot into it first" && [ "$(cat "$P"/bootc_*)" = "$before" ]'
sed -i -e '/^options/d' -e '/^initrd/d' -e "s|^linux .*|uki /EFI/Linux/bootc_$X.efi|" "$P/bootc_centos-2-1.conf"; run once "$A"; s=$?
check 'a unified kernel image: said, with the arguments' eval '[ $s != 0 ] && says "unified kernel image.*$A" && [ "$(ls "$P" | wc -l)" = 2 ]'
rm "$P"/*; run once "$A"; s=$?; check 'no entry of the booted system: said' eval '[ $s != 0 ] && says "no boot entry of the booted system"'

# ---- GRUB, whose entries are in /sysroot/boot
rm "$EFIVARS"/*; G=$T/sysroot/boot/loader/entries; entries "$T/sysroot/boot"; mkdir "$T/sysroot/boot/grub2"
echo 'if [ "${next_entry}" ]; then' > "$T/sysroot/boot/grub2/grub.cfg"; run once "$A"; s=$?
check 'GRUB: its environment has the next boot'"'"'s entry' eval '[ $s = 0 ] && [ -e "$G/0-xnulinux.conf" ] && called "^grub2-editenv $T/sysroot/boot/grub2/grubenv set next_entry=0-xnulinux$" && not called "^bootctl"'
run remove; check '... and no more' eval '[ ! -e "$G/0-xnulinux.conf" ] && called "^grub2-editenv .* unset next_entry$"'
echo blscfg > "$T/sysroot/boot/grub2/grub.cfg"; run once "$A"; s=$?
check 'a GRUB that takes none: the entry is there, to be picked' eval '[ $s = 0 ] && [ -e "$G/0-xnulinux.conf" ] && says "pick it in its menu" && not called "^grub2-editenv"'
run remove
echo "root=x ostree=/ostree/boot.1/default/0123/0" > "$CMDLINE"; rm "$G"/*
printf 'title A\nversion 2\nlinux /a\noptions root=x ostree=/ostree/boot.1/default/0123/0\n' > "$G/ostree-2.conf"
run_ostree() { local r; : > "$OSTREE"; run "$@"; r=$?; rm "$OSTREE"; return $r; }
run_ostree always "$A"; s=$?; check 'ostree: by its own argument' eval '[ $s = 0 ] && grep -q "0123/0 $A$" "$G/ostree-2.conf" && not called "^grubby .*--update-kernel=ALL"'

# ---- systemd-boot, and a system of packages
systemd_boot; echo "root=x ro" > "$CMDLINE"; rm "$ALWAYS"
for v in 7.3.4 7.2.1; do printf 'title A\nversion %s\nlinux /%s/linux\noptions root=x\n' $v+16k $v+16k > "$P/id-$v+16k.conf"; done
run always "$A"; s=$?; check 'packages: the running kernel'"'"'s partition, every kernel and those to come' eval '[ $s = 0 ] && called "^grubby -b [^ ]* .*--update-kernel=ALL --args=$A$" && [ "$(grep -l " $A\$" "$P"/id-*.conf | wc -l)" = 2 ]'

# ---- ... of a distribution without grubby (this machine's commands but for one of its own)
rm "$T/bin/grubby" "$ALWAYS"; N=$T/nogrubby; mkdir "$N"; for f in /bin/* /usr/bin/* /usr/sbin/*; do case $f in */grubby) ;; *) ln -sf "$f" "$N/" ;; esac; done
rung() { PATH=$T/bin:$N run "$@"; }
rm "$P"/*; printf 'title Arch\nlinux /vmlinuz-linux\noptions root=x movablecore=2G\noptions quiet rw\n' > "$P/arch.conf"; before=$(cat "$P/arch.conf")
echo 'root=x quiet' > "$KERNEL_CMDLINE"
rung once "$A"; s=$?; check 'an entry without a version, and nothing that says it is the booted one: said' eval '[ $s != 0 ] && says "no boot entry"'
{ printf '\6\0\0\0'; printf 'arch.conf\0' | sed 's/./&\x00/g'; } > "$EFIVARS/LoaderEntrySelected-x"
rung once "$A"; s=$?; check '... systemd-boot says it: found, an argument of the same name replaced' eval '[ $s = 0 ] && grep -qx "options root=x $A" "$P/0-xnulinux.conf" && grep -qx "options quiet rw" "$P/0-xnulinux.conf" && [ "$(cat "$P/arch.conf")" = "$before" ]'
rung always "$A"; s=$?; check '... always, for the kernels to come too' eval '[ $s = 0 ] && grep -qx "options root=x $A" "$P/arch.conf" && [ "$(cat "$KERNEL_CMDLINE")" = "root=x quiet $A" ]'
rung remove; s=$?; check '... and taken away' eval '[ $s = 0 ] && [ "$(cat "$KERNEL_CMDLINE")" = "root=x quiet" ] && not grep -q movablecore "$P/arch.conf"'

# ---- GRUB's generated menu
export DEFAULTS=$T/default-grub GRUBS="$T/none $T/grub"; mkdir "$T/grub"; C=$T/grub/custom.cfg
echo 'BOOT_IMAGE=/boot/vmlinuz-6.17.0-9-generic root=UUID=x ro' > "$CMDLINE"
printf 'GRUB_DEFAULT=0\nGRUB_CMDLINE_LINUX="console=tty1"' > "$DEFAULTS"; echo >> "$DEFAULTS"; before=$(cat "$DEFAULTS")
cat > "$T/menu" <<'EOF'
if [ "${next_entry}" ] ; then
   set default="${next_entry}"
fi
menuentry 'Ubuntu' --class ubuntu $menuentry_id_option 'simple' {
	load_video
	if [ x$grub_platform = xxen ]; then insmod xzio; fi
	linux	/boot/vmlinuz-6.18.0-1-generic root=UUID=x ro CMDLINE
	initrd	/boot/initrd.img-6.18.0-1-generic
}
submenu 'Advanced options for Ubuntu' {
	menuentry 'Ubuntu, with Linux 6.17.0-9-generic' {
		insmod gzio
		linux	/boot/vmlinuz-6.17.0-9-generic root=UUID=x ro CMDLINE
		initrd	/boot/initrd.img-6.17.0-9-generic
	}
	menuentry 'Ubuntu, with Linux 6.17.0-9-generic (recovery mode)' {
		linux	/boot/vmlinuz-6.17.0-9-generic root=UUID=x ro recovery CMDLINE
	}
}
if [ -f  ${config_directory}/custom.cfg ]; then
  source ${config_directory}/custom.cfg
fi
EOF
stub update-grub <<'EOF'
[ ! -e "$T/broken" ] || exit 1
c=$(. "$DEFAULTS"; echo "$GRUB_CMDLINE_LINUX"); sed "s|CMDLINE|$c|" "$T/menu" > "$T/grub/grub.cfg"
EOF
stub findmnt <<< 'case $2 in FSTYPE) cat "$T/fstype" ;; *) echo /dev/p1 ;; esac'; stub lsblk <<< 'echo part; echo disk'; echo ext4 > "$T/fstype"
update-grub
grub() { : > "$T/calls"; /bin/bash "$T/repo/tools/setup/grub.sh" "$@" > "$T/out" 2>&1; }
echo "# mine" > "$C"; grub once "$A"; s=$?
check 'GRUB: the running kernel'"'"'s own entry with the arguments, not its rescue one' eval '[ $s = 0 ] && grep -q "vmlinuz-6.17.0-9-generic root=UUID=x ro console=tty1 $A$" "$C" && not grep -qE "recovery|6.18" "$C" && grep -q "initrd.img-6.17.0-9" "$C" && [ "$(grep -c "^}" "$C")" = 1 ]'
check '... for the next boot only' called "^grub2-editenv $T/grub/grubenv set next_entry=xnulinux$"
grub once "$A"; check '... once, however often' [ "$(grep -c menuentry "$C")" = 1 ]
echo btrfs > "$T/fstype"; grub once "$A"; s=$?; echo ext4 > "$T/fstype"
check '... where GRUB cannot write: to be picked in the menu' eval '[ $s = 0 ] && says "pick it in the menu" && not called " set next_entry"'
grub always "$A"; s=$?; check '... always: every kernel, by /etc/default/grub' eval '[ $s = 0 ] && [ "$(grep -c "console=tty1 $A$" "$T/grub/grub.cfg")" = 3 ] && [ "$(cat "$C")" = "# mine" ]'
grub always "movablecore=60%"; check '... another size: in place of the one before' eval 'grep -q "tty1 movablecore=60%$" "$T/grub/grub.cfg" && not grep -q "$A" "$T/grub/grub.cfg"'
grub remove; s=$?; check '... and taken away again' eval '[ $s = 0 ] && [ "$(cat "$DEFAULTS")" = "$before" ] && not grep -q movablecore "$T/grub/grub.cfg"'
: > "$T/broken"; grub always "$A"; s=$?; check 'a menu that is not generated: said, and nothing left' eval '[ $s != 0 ] && says "is as it was" && [ "$(cat "$DEFAULTS")" = "$before" ]'
echo "BOOT_IMAGE=/other root=x" > "$CMDLINE"; grub once "$A"; s=$?; check 'a kernel that is in no entry: said' eval '[ $s != 0 ] && says "no entry in" && [ "$(cat "$C")" = "# mine" ]'
finish
