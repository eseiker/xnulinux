#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Mac: the files of the hosted system's macOS disk as layers (tar), for disk.sh to put onto an HFS+ disk.
#   export.sh DISK_DIR OUT_DIR
# DISK_DIR has mac.img, mac.conf and trustcache.bin: prepare.sh's ~/xnulinux-mac/disk (scripts/mk-macvm-disk.sh). It is
# only read: the work is on an APFS clone, attached read-only. OUT_DIR, a new directory, gets
#   10-system.tar     the System volume, and the cryptexes' files from the Preboot volume
#   20-data.tar       the Data volume's side of Apple's firmlinks: Applications, Library, private, Users, ...
#   30-xnulinux.tar   what an HFS+ root needs besides
#   change/40-change.tar   a small layer of ours to try an update with: Chess gone, a file added, a file changed
#   trustcache.bin
# All of it but the last two layers is Apple's: it stays on your own machines (tools/asahi/README.md).
set -euo pipefail
[ $# = 2 ] || { sed -n '4,5p' "$0" | cut -c3- >&2; exit 2; }
H=$(cd "$(dirname "$0")" && pwd); IN=$1 OUT=$2
[ "$(uname -s)" = Darwin ] || { echo "export.sh runs on a Mac" >&2; exit 1; }
for f in mac.img mac.conf trustcache.bin; do [ -s "$IN/$f" ] || { echo "no $IN/$f: tools/asahi/mac/prepare.sh first" >&2; exit 1; }; done
[ ! -e "$OUT" ] || { echo "$OUT is there already" >&2; exit 1; }
sudo -v	# (macOS's files are root's)
mkdir -p "$(dirname "$OUT")"; W=$(mktemp -d "$(dirname "$OUT")/.export.XXXXXX"); DEV=; T=
cleanup() {
  local m
  [ -z "$T" ] || kill "$T" 2>/dev/null || true
  for m in sys data preboot; do ! mount | grep -qF " on $W/$m (" || diskutil unmount force "$W/$m" >/dev/null || true; done
  if [ -z "$DEV" ] || hdiutil detach "$DEV" -force >/dev/null; then sudo rm -rf "$W"
  else echo "$DEV is still attached: hdiutil detach $DEV, then delete $W" >&2; fi
}
trap cleanup EXIT
W=$(cd "$W" && pwd -P)
while sleep 60; do sudo -n true; done & T=$!	# the long steps outlast sudo's five minutes

cp -c "$IN/mac.img" "$W/mac.img"
DEV=$(hdiutil attach -readonly -imagekey diskimage-class=CRawDiskImage -nomount "$W/mac.img" | awk '/GUID_partition_scheme/ {print $1}')
sleep 3	# the containers' disks appear after the attach returns
vol() {	# the APFS volume named $1 in this image's main container
  local v
  for v in $(diskutil list | awk '/APFS Volume/ {print $NF}'); do
    diskutil info "$v" | grep -q "APFS Physical Store: *$(basename "$DEV")s2$" || continue
    if diskutil info "$v" | grep -q "Volume Name: *$1$"; then echo "$v"; return; fi
  done
  echo "no volume $1 in $IN/mac.img" >&2; return 1
}
mnt() {	# mnt VOLUME DIRECTORY, with the files' owners
  mkdir "$W/$2"; sudo mount -t apfs -o rdonly,nobrowse,owners "/dev/$1" "$W/$2"
}
v=$(vol "Macintosh HD"); mnt "$v" sys
v=$(vol Data); mnt "$v" data
v=$(vol Preboot); mnt "$v" preboot
S=$W/sys D=$W/data P=$W/preboot L=$W/out
mkdir "$L" "$L/change"

# Apple's list of the places where the System volume leads over to the Data volume: "/PATH<tab>PATH on the Data volume"
SYSTEM=() DATA=()
while IFS=$'\t' read -r on_system on_data; do
  [ -n "$on_data" ] || continue
  SYSTEM+=(--skip "$on_system")
  if sudo test -d "$D/$on_data"; then DATA+=(--tree "$D/$on_data=$on_system"); fi
done < "$S/usr/share/firmlinks"
[ ${#DATA[@]} -gt 0 ] || { echo "$S/usr/share/firmlinks names nothing that is on the Data volume" >&2; exit 1; }

echo "== the System volume (minutes)"
sudo python3 "$H/layers.py" pack "$L/10-system.tar" --tree "$S=" "${SYSTEM[@]}" \
  --tree "$P/Cryptexes/OS=System/Volumes/Preboot/Cryptexes/OS" --tree "$P/Cryptexes/App=System/Volumes/Preboot/Cryptexes/App"
echo "== the Data volume"
sudo python3 "$H/layers.py" pack "$L/20-data.tar" "${DATA[@]}" --skip private/var/vm

# HFS+ has no volume group. Paths through /System/Volumes/Data (/home is a link to one) come back to the root, and
# dyld finds the shared cache where it was before the cryptexes (as the HFS+ disks of 5f4b9d5 had it).
X=$W/x; mkdir -p "$X/System/Volumes"; ln -s ../.. "$X/System/Volumes/Data"
if [ ! -e "$S/System/Library/dyld" ]; then
  mkdir -p "$X/System/Library"; ln -s /System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld "$X/System/Library/dyld"
fi
# the job that remounts Preboot, a volume of its own on APFS only
python3 "$H/layers.py" pack "$L/30-xnulinux.tar" --root-owned --tree "$X/System/Volumes/Data=System/Volumes/Data" \
  $([ ! -L "$X/System/Library/dyld" ] || echo "--tree=$X/System/Library/dyld=System/Library/dyld") \
  --whiteout Library/LaunchDaemons/xnulinux.preboot.plist

C=$W/c; mkdir -p "$C"
echo "layer 2 was here" > "$C/layer-2.txt"; echo "xnulinux: this macOS has layer 2" > "$C/motd"; chmod 644 "$C"/*
python3 "$H/layers.py" pack "$L/change/40-change.tar" --root-owned --whiteout System/Applications/Chess.app \
  --tree "$C/layer-2.txt=Applications/layer-2.txt" --tree "$C/motd=private/etc/motd"

cp "$IN/trustcache.bin" "$L/"
sudo chown -R "$(id -u):$(id -g)" "$L"
for m in preboot data sys; do diskutil unmount "$W/$m" >/dev/null; done
hdiutil detach "$DEV" >/dev/null; DEV=
mv "$L" "$OUT"
ls -l "$OUT" "$OUT/change"
