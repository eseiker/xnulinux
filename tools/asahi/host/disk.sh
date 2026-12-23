# SPDX-License-Identifier: GPL-2.0-only
# Sourced by run.sh:
#   on_usb FILE        whether the filesystem FILE is on is on a drive behind USB, through whatever is in between (a
#                      partition, LUKS, LVM)
#   usb_reset_resume   whether this boot resets the USB controllers after a sleep (xhci_hcd.quirks=0x80, boot-once.sh)
QUIRKS=${QUIRKS:-/sys/module/xhci_hcd/parameters/quirks}	# (another: tests/scripts)
on_usb() {
  local dev; dev=$(findmnt -n -o SOURCE --nofsroot -T "$(readlink -f "$1")") || return 1
  [[ $dev = /dev/* ]] || return 1		# (a network's filesystem, one in memory)
  lsblk -s -n -r -o TRAN "$dev" | grep -x usb > /dev/null	# (not -q: under pipefail lsblk must not be cut off)
}
usb_reset_resume() { local q; q=$(cat "$QUIRKS") && (( q & 0x80 )); }
