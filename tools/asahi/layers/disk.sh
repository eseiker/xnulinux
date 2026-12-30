#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On Linux or a Mac, as root: layers (export.sh) onto a journaled HFS+ disk that the hosted system starts from.
#   disk.sh new OUT_DIR LAYERS...           a new disk
#   disk.sh update OLD_DIR OUT_DIR LAYERS...    OLD_DIR's disk with these layers in place of its own, and the user's files
#                                           kept (layers.py says how). OLD_DIR is only read: to go back, start from it.
# LAYERS: .tar files, the first at the bottom, or a directory of them (its *.tar by name). All of them each time, not only
# the new one. OUT_DIR, a new directory, gets mac.img, mac.conf (MAC_CONF= and DISK= of scripts/xnulinux-boot.sh) and
# trustcache.bin. SIZE (80g) is a new disk's; its empty part takes no room.
# On Linux: hfsprogs (hfsplus-tools), gdisk, and a kernel with hfsplus. An update there is a reflink copy on btrfs and XFS,
# a full one elsewhere.
set -euo pipefail
usage() { sed -n '4,6p' "$0" | cut -c3- >&2; exit 2; }
H=$(cd "$(dirname "$0")" && pwd); OS=$(uname -s); SIZE=${SIZE:-80g}
OLD=
case ${1:-} in
  new) [ $# -ge 3 ] || usage; OUT=$2; shift 2 ;;
  update) [ $# -ge 4 ] || usage; OLD=$2 OUT=$3; shift 3
    for f in mac.img trustcache.bin; do [ -s "$OLD/$f" ] || { echo "no $OLD/$f" >&2; exit 1; }; done ;;
  *) usage ;;
esac
[ ! -e "$OUT" ] || { echo "$OUT is there already" >&2; exit 1; }
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0" >&2; exit 1; }
[ "$OS" != Linux ] || modprobe hfsplus || { echo "this kernel has no hfsplus (CONFIG_HFSPLUS_FS): run this on the Mac" >&2; exit 1; }
LAYERS=() TRUST=${OLD:+$OLD/trustcache.bin}
for l in "$@"; do
  if [ -d "$l" ]; then
    n=${#LAYERS[@]}
    for t in "$l"/*.tar; do [ ! -f "$t" ] || LAYERS+=("$t"); done
    [ ${#LAYERS[@]} -gt "$n" ] || { echo "no *.tar in $l" >&2; exit 1; }
    [ ! -s "$l/trustcache.bin" ] || TRUST=$l/trustcache.bin
  elif [ -f "$l" ]; then LAYERS+=("$l")
  else echo "no $l" >&2; exit 1; fi
done
[ -n "$TRUST" ] || { echo "no trustcache.bin: give the directory export.sh made" >&2; exit 1; }
[ -z "$OLD" ] || python3 "$H/layers.py" volume "$OLD/mac.img" >/dev/null	# before anything is copied: shut down cleanly?

mkdir -p "$(dirname "$OUT")"; W=$(mktemp -d "$(dirname "$OUT")/.disk.XXXXXX"); W=$(cd "$W" && pwd -P)
IMG=$W/mac.img M=$W/mnt DEV= PART=; mkdir "$M"
release() {	# 0: nothing of this run is mounted or attached any more
  if [ "$OS" = Linux ]; then
    ! mountpoint -q "$M" || umount "$M" || return 1
    [ -z "$DEV" ] || losetup -d "$DEV" || return 1
  else
    if mount | grep -qF " on $M ("; then umount "$M" || return 1; fi
    [ -z "$DEV" ] || hdiutil detach "$DEV" -force >/dev/null || return 1	# nothing is mounted: a busy device is Spotlight's
  fi
  DEV=
}
trap 'if release; then rm -rf "$W"; else echo "$W/mnt is still mounted: unmount it, then delete $W" >&2; fi' EXIT
check() { if [ "$OS" = Linux ]; then fsck.hfsplus -fn "$PART"; else fsck_hfs -fn "$PART"; fi; }
attach() {	# the volume at $M, read-write
  if [ "$OS" = Linux ]; then
    DEV=$(losetup --show -fP "$IMG")
    [ -n "$OLD" ] || mkfs.hfsplus -J -v macOS "${DEV}p1" >/dev/null
    # partition 1 of a disk made here, 2 of one made on a Mac, after the EFI partition
    for PART in "$DEV"p*; do [ "$(blkid -o value -s TYPE "$PART")" != hfsplus ] || break; done
    check
    mount -t hfsplus -o rw,force "$PART" "$M"	# force: it has a journal, which is empty (layers.py volume)
  else
    DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$IMG" | awk 'NR == 1 {print $1}')
    if [ -z "$OLD" ]; then
      diskutil partitionDisk "$DEV" 1 GPT JHFS+ macOS 100% >/dev/null; diskutil unmountDisk "$DEV" >/dev/null
    fi
    PART=/dev/$(diskutil list "$DEV" | awk '/Apple_HFS/ {print $NF}')
    check
    mount -t hfs -o nobrowse,owners "$PART" "$M"
  fi
}

if [ -n "$OLD" ]; then
  echo "== a copy of $OLD/mac.img"
  if [ "$OS" = Linux ]; then cp --reflink=auto --sparse=always "$OLD/mac.img" "$IMG"; else cp -c "$OLD/mac.img" "$IMG"; fi
elif [ "$OS" = Linux ]; then
  truncate -s "$(echo "$SIZE" | tr a-z A-Z)" "$IMG"
  sgdisk -o -n 1:2048:0 -t 1:af00 -c 1:macOS "$IMG" >/dev/null
else mkfile -n "$SIZE" "$IMG"; fi
attach
echo "== the layers onto it (minutes for a new disk)"
python3 "$H/layers.py" apply "$M" "${LAYERS[@]}"
V=$(sed -n '/<key>ProductVersion</{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$M/System/Library/CoreServices/SystemVersion.plist")
[ -n "$V" ] || { echo "no ProductVersion in the layers' SystemVersion.plist" >&2; exit 1; }
rm -rf "$M/.fseventsd" "$M/.Spotlight-V100"
sync; umount "$M"; check; release
GUID=$(python3 "$H/layers.py" volume "$IMG")
printf 'ROOT_UUID=%s\nBOOT_UUID=%s\nMACOS=%s\n' "$GUID" "$GUID" "$V" > "$W/mac.conf"
cp "$TRUST" "$W/trustcache.bin"
rmdir "$M"; chmod 755 "$W"
[ -z "${SUDO_UID:-}" ] || chown -R "$SUDO_UID:$SUDO_GID" "$W"
trap - EXIT; mv "$W" "$OUT"
echo "== $OUT"; cat "$OUT/mac.conf"; du -sh "$OUT"
