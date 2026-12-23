#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Asahi host, as root: a boot with the hosted system's memory set aside.
#   boot-once.sh          a boot entry beside the default one, for the same kernel, with ARGS added to its command line, and
#                         the next boot (that one only) set to it. The default entry is not touched: a boot after that
#                         one, or after one that failed, is the usual one again
#   boot-once.sh always   ARGS on every kernel's command line, the ones installed later included (grubby)
#   boot-once.sh remove   both taken away
# That is with GRUB. Where psboot is the boot loader, no boot entry is touched, which on a bootc system are bootc's: psboot
# gives the arguments to the entry it boots, for the next boot (psbootctl once) or for each (psbootctl config, psboot/config
# on the ESP), whatever image is installed later. PSBOOTCTL: psbootctl, where root's PATH does not have it.
# Either way fki.ko is loaded early in a boot with ARGS and in no other (a systemd unit, xnulinux-fki.service), while the
# area is still empty: it reserves the area but for 256 MiB, and lends it to Linux until the hosted system starts. That
# is for an installed fki.ko (tools/dkms/install.sh, tools/bootc/install.sh); one built by hand is loaded by run.sh.
#   boot-once.sh args     what ARGS are for this Mac, and nothing else
#
# ARGS (cma=SIZE@ADDRESS nokaslr, SIZE and ADDRESS worked out from this Mac's memory): Linux keeps all of its memory, and
# SIZE of it are an area only movable pages go to (processes' memory, the page cache: not the kernel's own nor a
# driver's or the GPU's buffers, so not all of the memory can be such an area), which fki.ko reserves.
# CMA_PERCENT (75) is how much of the memory the area is: what the boot loader and the kernel put at the top of RAM (1.5 GiB)
# and the first 6 GiB stay out of it, and it is 6 GiB at least. cma=23G@0x10180000000 on a 32 GB M2 Pro, cma=6G@... on a
# 16 GB M1 Pro, whose RAM is in two pieces. (Linux's cma= has a size only, no share of the memory.) mem=6G instead
# (ARGS="mem=6G nokaslr") takes the memory away from Linux, and with it the pages at the top of RAM the GPU driver needs
# ("ttb at 0x103fff78000 is not mapped", no render node). nokaslr: the kernel stays where the boot loader put it, and
# Linux's own tables stay out of the hosted kernel's address window.
set -euo pipefail
E=${ENTRIES:-/boot/loader/entries}; IOMEM=${IOMEM:-/proc/iomem}; ALWAYS=${ALWAYS:-/etc/xnulinux-boot-args}	# (other files: tests/scripts)
UNIT=${UNIT:-/etc/systemd/system/xnulinux-fki.service}; NM=${NM:-/etc/NetworkManager/conf.d}
LOADER_INFO=${LOADER_INFO:-/sys/firmware/efi/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f}
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0" >&2; exit 1; }
H=$(cd "$(dirname "$0")" && pwd)
S=$(dirname "$(readlink -f "$0")"); . "$S/modules.sh"; . "$S/../../bootc/container.sh"

case $(tr -d '\0' 2>/dev/null < "$LOADER_INFO") in *psboot*) PSBOOT=1 ;; *) PSBOOT= ;; esac	# (UTF-16; no such file: another boot loader)
psbootctl() {
  local p=${PSBOOTCTL:-}; [ -n "$p" ] || p=$(type -P psbootctl) ||
    { echo "psboot starts this Mac, and psbootctl is not in root's PATH: PSBOOTCTL=/path/to/psbootctl (it is in psboot's releases)" >&2; return 1; }
  "$p" "$@"
}
keys() { tr ' ' '\n' < "$ALWAYS" | cut -d= -f1; }	# of the arguments `always` wrote

cma_args() {
  python3 - "$IOMEM" "${CMA_PERCENT:-75}" <<'PY'
import re, sys
ram = [(int(a, 16), int(b, 16) + 1) for a, b in re.findall(r'^([0-9a-f]+)-([0-9a-f]+) : System RAM', open(sys.argv[1]).read(), re.M)]
G = 1 << 30
total = sum(b - a for a, b in ram)
if total < 14 * G:
    sys.exit('this Mac has %.1f GiB of memory: the hosted system takes 6 GiB beside Linux, on a Mac with 16 or more' % (total / G))
percent = int(sys.argv[2]) if sys.argv[2].isdigit() else 0
if not 1 <= percent <= 90:
    sys.exit('CMA_PERCENT=%s: 1 to 90, of the memory' % sys.argv[2])
base = (ram[0][0] & ~(4 * G - 1)) + 6 * G	# RAM starts some MiB above a multiple of 4 GiB (0x800000000, 0x10000000000)
# the boot loader puts Linux's image, the initrd and the device tree at the top of the piece of RAM the area is in
top = max([b for a, b in ram if a <= base], default=base)
size = max(6, min(total * percent // 100, top - base - 3 * G // 2) // G)
if base + size * G > top:
    sys.exit('no %d GiB of memory in one piece at %#x (%s): give ARGS="cma=SIZE@ADDRESS nokaslr"' % (size, base, sys.argv[1]))
print('cma=%dG@%#x nokaslr' % (size, base))
PY
}

fki_at_boot() {	# the unit for a boot with ARGS, where they have an area and fki.ko is installed
  local area size ko load order
  area=$(tr ' ' '\n' <<< "$ARGS" | grep '^cma=' || true); size=${area#cma=}; size=${size%%@*}
  case $size in *G) size=$(( ${size%G} * 1024 )) ;; *M) size=${size%M} ;; *) return 0 ;; esac
  ko=$(installed fki "$(uname -r)") || { echo "no fki.ko is installed: run.sh loads the one built by hand, not the boot"; return 0; }
  # DKMS's is in the root's file system. /var may be one of its own, which is there later; and a kernel that is new has
  # none there until it is built (xnulinux-modules.service)
  case $ko in
    "$VARMOD"/*) load="$(command -v insmod) $VARMOD/%v/fki.ko"
      order="RequiresMountsFor=$VARMOD"$'\n'"ConditionPathExists=$VARMOD/%v/fki.ko"$'\n'"Before=sysinit.target" ;;
    *) load="$(command -v modprobe) fki"; order="Before=local-fs-pre.target sysinit.target" ;;
  esac
  cat > "$UNIT" <<EOF
[Unit]
Description=xnulinux: fki.ko, with the hosted system's memory reserved and lent to Linux until it starts
DefaultDependencies=no
ConditionKernelCommandLine=$area
$order

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$load reserve_mb=$(( (size - 256) / 2 * 2 ))

[Install]
WantedBy=sysinit.target
EOF
  systemctl daemon-reload; systemctl enable -q "$(basename "$UNIT")"
  # its xnu0, the hosted system's link, is there before NetworkManager is, which would ask it for DHCP (run.sh)
  [ ! -d "$NM" ] || printf '[keyfile]\nunmanaged-devices=interface-name:xnu0\n' > "$NM/xnulinux.conf"
}

case ${1:-} in
  ""|always|args) ARGS=${ARGS:-$(cma_args)} ;;
  remove)
    if [ -n "$PSBOOT" ]; then
      psbootctl once	# (without words: none)
      if [ -e "$ALWAYS" ]; then psbootctl config unset $(keys); rm -f "$ALWAYS"; fi
    else
      rm -f "$E"/*-xnulinux.conf; grub2-editenv - unset next_entry
      # what `always` wrote, as it wrote it
      if [ -e "$ALWAYS" ]; then
        grubby --update-kernel=ALL --remove-args="$(cat "$ALWAYS")"; rm -f "$ALWAYS"
      fi
    fi
    if [ -e "$UNIT" ]; then systemctl disable -q "$(basename "$UNIT")"; rm -f "$UNIT" "$NM/xnulinux.conf"; systemctl daemon-reload; fi
    echo "removed: the xnulinux boot entry, any next boot set to it, its arguments on every kernel, and fki.ko at boot"; exit 0 ;;
  *) echo "usage: $0 [always|remove|args]" >&2; exit 2 ;;
esac
if [ "${1:-}" = args ]; then echo "$ARGS"; exit 0; fi

if [ -n "$PSBOOT" ]; then
  if [ "${1:-}" = always ]; then
    [ ! -e "$ALWAYS" ] || psbootctl config unset $(keys)
    psbootctl config set $ARGS; echo "$ARGS" > "$ALWAYS"; fki_at_boot
    echo "every boot has $ARGS (boot-once.sh remove: without again). Reboot, then: sudo bash $H/run.sh"
  else
    psbootctl once $ARGS; fki_at_boot
    echo "the next boot has $ARGS, once. Reboot, then: sudo bash $H/run.sh"
  fi
  exit 0
fi
! image_host || { echo "the boot entries here are an image's, and psboot is not the boot loader, the one this knows for that: give the kernel these arguments yourself: $ARGS" >&2; exit 1; }

if [ "${1:-}" = always ]; then
  [ ! -e "$ALWAYS" ] || grubby --update-kernel=ALL --remove-args="$(cat "$ALWAYS")"
  echo "$ARGS" > "$ALWAYS"
  grubby --update-kernel=ALL --args="$ARGS"
  fki_at_boot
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
fki_at_boot
grub2-editenv - set next_entry="$N"
echo "new entry $E/$N.conf:"; sed 's/^/    /' "$E/$N.conf"
echo "grub environment:"; grub2-editenv - list | sed 's/^/    /'
echo "the next boot is this entry, once. Reboot, then: sudo bash $H/run.sh"
