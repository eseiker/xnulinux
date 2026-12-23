# SPDX-License-Identifier: GPL-2.0-only
# Sourced by run.sh: on_usb FILE: whether the filesystem FILE is on is on a drive behind USB, through whatever is in between
# (a partition, LUKS, LVM).
on_usb() {
  local dev; dev=$(findmnt -n -o SOURCE --nofsroot -T "$(readlink -f "$1")") || return 1
  [[ $dev = /dev/* ]] || return 1		# (a network's filesystem, one in memory)
  lsblk -s -n -r -o TRAN "$dev" | grep -x usb > /dev/null	# (not -q: under pipefail lsblk must not be cut off)
}
