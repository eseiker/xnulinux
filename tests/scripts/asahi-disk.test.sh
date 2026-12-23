#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/host/disk.sh over a stand-in findmnt and lsblk: a disk image on a USB drive is told from one that is not.
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/asahi/host/disk.sh
. "$T/repo/tools/asahi/host/disk.sh"
stub findmnt <<'EOF'
cat "$T/source"
EOF
stub lsblk <<'EOF'
cat "$T/trans"
EOF
image=$T/mac.img; : > "$image"; ln -s "$image" "$T/link.img"

echo /dev/sda1 > "$T/source"; printf '\nusb\n' > "$T/trans"
check 'a partition of a USB drive' on_usb "$image"
check '... whose own drive is asked for, and what is under it' called '^lsblk -s .*/dev/sda1$'
on_usb "$T/link.img"
check 'a link to the image: where the image is' eval '[ "$(tail -2 "$T/calls" | grep -c "^findmnt .*$(readlink -f "$image")\$")" = 1 ]'

echo /dev/mapper/luks > "$T/source"; printf '\n\nusb\n' > "$T/trans"
check 'an encrypted one on a USB drive' on_usb "$image"

echo /dev/nvme0n1p5 > "$T/source"; printf 'nvme\nnvme\n' > "$T/trans"
check 'not the internal drive' eval '! on_usb "$image"'

echo tmpfs > "$T/source"; printf 'usb\n' > "$T/trans"; : > "$T/calls"
check 'not a filesystem without a device' eval '! on_usb "$image"'
check '... and lsblk is not asked about it' eval '! called "^lsblk"'
finish
