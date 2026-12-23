#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the host, as root: a boot whose kernel keeps most of the memory for pages it can move, which is what the hosted system
# is given (fki.ko: Linux's pages, moved out of the way and handed over). Without such a boot the hosted system starts too,
# with what Linux can give up at that moment: less, the longer the machine has been running.
#   boot-once.sh          a boot entry beside the default one, for the same kernel, with ARGS added to its command line, and
#                         the next boot (that one only) set to it. The default entry is not touched: a boot after that
#                         one, or after one that failed, is the usual one again
#   boot-once.sh always   ARGS on every kernel's command line, the ones installed later included (grubby)
#   boot-once.sh remove   both taken away
# That is Fedora's and CentOS's GRUB, with grubby. On an image's system (bootc) and with systemd-boot it is the same by way of
# tools/setup/entries.sh, which finds the boot entries where they are there, and with the GRUB of the other distributions of
# tools/setup/grub.sh. With another boot loader this says what to add to its kernel command line.
#   boot-once.sh args     what ARGS are for this machine, and nothing else
#
# ARGS (movablecore=50%): that share of the memory is only for pages Linux can move, processes'
# memory and the page cache, and Linux uses all of it for them while no hosted system runs. The kernel's own memory, the
# drivers' and the GPU's buffers have the rest, and where that is full Linux kills programs, however much is free beside it: a
# desktop and the hosted system's own drawing filled the quarter that 75% leaves of 32 GB. The hosted system takes half of the
# memory at most (run.sh's RAM_MB): a larger share is for a larger RAM_MB alone. (mem=6G instead
# takes the memory above 6 GiB away from Linux, for a carve-out: run.sh. It takes the pages at the top of RAM the Mac's GPU
# driver needs with it, "ttb at 0x103fff78000 is not mapped", no render node.)
# A Mac gets xhci_hcd.quirks=0x80 beside them (another xhci_hcd.quirks= in ARGS: that one), XHCI_RESET_ON_RESUME: its USB
# controllers are reset after a sleep. The link of a USB 3 drive does not wake there otherwise (it stays in U3), and Linux
# takes the drive for a new one: what was open on it is lost.
set -euo pipefail
E=${ENTRIES:-/boot/loader/entries}; ALWAYS=${ALWAYS:-/etc/xnulinux-boot-args}	# (other files: tests/scripts)
UNIT=${UNIT:-/etc/systemd/system/xnulinux-fki.service}; NM=${NM:-/etc/NetworkManager/conf.d}
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0" >&2; exit 1; }
H=$(cd "$(dirname "$0")" && pwd)
S=$(dirname "$(readlink -f "$0")"); . "$S/modules.sh"; . "$S/../../setup/distro.sh"

elsewhere() { image_host || one_shot_loader; }	# not grub2-editenv's and /boot/loader/entries
entries() { bash "$S/../../setup/entries.sh" "$@"; }
bls() { type -P grubby > /dev/null && ls "$E"/*.conf > /dev/null 2>&1; }	# GRUB with an entry's file for each kernel
menu() { local d; for d in ${GRUBS:-/boot/grub /boot/grub2}; do [ ! -e "$d/grub.cfg" ] || return 0; done; return 1; }
grub() { bash "$S/../../setup/grub.sh" "$@"; }

# An earlier version loaded fki.ko at boot, with a reservation this one's does not have
old_unit() {
  [ -e "$UNIT" ] && ! grep -q carve_base= "$UNIT" || return 0	# (scripts/vm-install-fki-service.sh's has that name too)
  systemctl disable -q "$(basename "$UNIT")"; rm -f "$UNIT" "$NM/xnulinux.conf"; systemctl daemon-reload
}

case ${1:-} in
  ""|always|args)
    ARGS=${ARGS:-movablecore=50%}
    if mac && [[ " $ARGS" != *" xhci_hcd.quirks="* ]]; then ARGS+=" xhci_hcd.quirks=0x80"; fi ;;
  remove)
    if elsewhere; then entries remove
    elif ! bls && menu; then grub remove
    elif bls; then
      rm -f "$E"/*-xnulinux.conf; grub2-editenv - unset next_entry
      # what `always` wrote, as it wrote it
      if [ -e "$ALWAYS" ]; then
        grubby --update-kernel=ALL --remove-args="$(cat "$ALWAYS")"; rm -f "$ALWAYS"
      fi
    fi
    old_unit
    echo "removed: the xnulinux boot entry, any next boot set to it, and its arguments on every kernel"; exit 0 ;;
  *) echo "usage: $0 [always|remove|args]" >&2; exit 2 ;;
esac
if [ "${1:-}" = args ]; then echo "$ARGS"; exit 0; fi
old_unit

if elsewhere; then
  entries "${1:-once}" "$ARGS"
  echo "Reboot, then: sudo bash $H/run.sh (boot-once.sh remove: as before)"; exit 0
fi
if ! bls; then
  menu || { echo "this machine starts Linux with a boot loader this does not know: add to its kernel command line, by hand: $ARGS" >&2; exit 1; }
  grub "${1:-once}" "$ARGS"
  echo "Reboot, then: sudo bash $H/run.sh (boot-once.sh remove: as before)"; exit 0
fi

if [ "${1:-}" = always ]; then
  [ ! -e "$ALWAYS" ] || grubby --update-kernel=ALL --remove-args="$(cat "$ALWAYS")"
  echo "$ARGS" > "$ALWAYS"
  grubby --update-kernel=ALL --args="$ARGS"
  echo "every kernel boots with $ARGS (boot-once.sh remove: without again). Reboot, then: sudo bash $H/run.sh"; exit 0
fi

ID=$(grub2-editenv - list | sed -n 's/^saved_entry=//p')
[ -n "$ID" ] && [ -f "$E/$ID.conf" ] || { echo "no file for the default entry ($ID) in $E" >&2; exit 1; }
# the entry's kernel is the running one, or another DKMS built the modules for (a kernel update not booted yet)
KV=$(awk '$1 == "version" { print $2 }' "$E/$ID.conf")
[ "$KV" = "$(uname -r)" ] || { installed fki "$KV" && installed xnu "$KV"; } > /dev/null 2>&1 ||
  { echo "the default entry ($ID) is for the kernel $KV, which has no fki.ko and xnu.ko: sudo bash tools/dkms/install.sh" >&2; exit 1; }
N=$ID-xnulinux
sed -E -e "s/^(title .*)\$/\1 [xnulinux: $ARGS]/" -e "s/^(options .*)\$/\1 $ARGS/" "$E/$ID.conf" > "$E/$N.conf"
chmod 644 "$E/$N.conf"
grep -q "^options .* $ARGS\$" "$E/$N.conf" || { rm -f "$E/$N.conf"; echo "$E/$ID.conf has no options line to add to" >&2; exit 1; }
for f in "$E"/*-xnulinux.conf; do [ "$f" = "$E/$N.conf" ] || rm -f "$f"; done	# (an earlier kernel's)
grub2-editenv - set next_entry="$N"
echo "new entry $E/$N.conf:"; sed 's/^/    /' "$E/$N.conf"
echo "grub environment:"; grub2-editenv - list | sed 's/^/    /'
echo "the next boot is this entry, once. Reboot, then: sudo bash $H/run.sh"
