#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/layers for real, with made-up files and as root: layers onto an HFS+ disk, files a user would make there, an
# update to a changed top layer, and back. On a Mac the layers come out of export.sh, from an APFS disk laid out as a macOS
# virtual machine's is; on Linux out of layers.py pack (hfsprogs, gdisk and the hfsplus module; a host without them fails).
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0" >&2; exit 1; }
H=$(cd "$(dirname "$0")" && pwd); L=$H/../../tools/asahi/layers; OS=$(uname -s)
W=$(mktemp -d); W=$(cd "$W" && pwd -P); DEV=; M=$W/mnt; mkdir "$M"
detach() {
  sync; if mount | grep -qF " $M "; then umount "$M"; fi
  if [ -n "$DEV" ]; then if [ "$OS" = Linux ]; then losetup -d "$DEV"; else hdiutil detach "$DEV" >/dev/null; fi; fi; DEV=
}
trap 'if detach; then rm -rf "$W"; else echo "$W is left: something of it is still mounted" >&2; fi' EXIT
export SIZE=300m
is() { [ "$(cat "$M/$1")" = "$2" ] || { echo "$1: $(cat "$M/$1"), expected $2" >&2; exit 1; }; }
gone() { [ ! -e "$M/$1" ] || { echo "$1 is still there" >&2; exit 1; }; }
put() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; }
CAFE=$(printf 'caf\303\251')	# HFS+ keeps names decomposed

# ---- made-up files of the three volumes
S=$W/sys D=$W/data P=$W/preboot
put "$S/System/Library/CoreServices/SystemVersion.plist" "$(printf '<key>ProductVersion</key>\n<string>27.3</string>')"
put "$S/bin/sh" shell; chmod 4755 "$S/bin/sh"; ln "$S/bin/sh" "$S/bin/bash"
put "$S/System/Applications/Chess.app/Contents/Info" chess
mkdir -p "$S/usr/share" "$S/System/Volumes/Data" "$S/System/Volumes/Preboot" "$S/Library" "$S/private" "$S/Users" "$S/Applications"
printf '/Applications\tApplications\n/Library\tLibrary\n/Users\tUsers\n/private\tprivate\n/opt\topt\n' > "$S/usr/share/firmlinks"
ln -s private/etc "$S/etc"
put "$D/private/etc/motd" ''; put "$D/private/etc/hosts" hosts; put "$D/private/var/db/SystemKey" key
put "$D/Library/LaunchDaemons/xnulinux.preboot.plist" job; put "$D/Users/someone/.zshrc" zsh; mkdir -p "$D/Applications"
put "$D/Library/$CAFE" composed
chown -R 501:20 "$D/Users/someone"
put "$P/Cryptexes/OS/System/Library/dyld/cache" cache; put "$P/Cryptexes/App/System/Applications/Safari.app/Info" safari

mkdir "$W/in"; echo trust > "$W/in/trustcache.bin"; echo MACOS=27.3 > "$W/in/mac.conf"
if [ "$OS" = Darwin ]; then
  mkfile -n 2g "$W/in/mac.img"	# APFS allows a container one volume for each 512 MB
  DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$W/in/mac.img" | awk 'NR == 1 {print $1}')
  # partition 2 is the main container, as in a macOS virtual machine's disk
  diskutil partitionDisk "$DEV" 2 GPT JHFS+ first 100m APFS "Macintosh HD" R >/dev/null
  diskutil list "$DEV"
  C=$(diskutil info "${DEV}s2" | awk '/APFS Container:/ {print $NF}')
  [ -n "$C" ] || { echo "no APFS container on ${DEV}s2" >&2; exit 1; }
  for v in Data Preboot; do diskutil apfs addVolume "$C" APFS "$v" -nomount >/dev/null; done
  mkdir "$W/vol"
  for v in "Macintosh HD:$S" "Data:$D" "Preboot:$P"; do
    n=$(diskutil list "$C" | awk -v n="${v%%:*}" 'index($0, " " n " ") {print $NF; exit}')
    if mount | grep -q "^/dev/$n on "; then diskutil unmount "$n" >/dev/null; fi
    mount -t apfs -o nobrowse,owners "/dev/$n" "$W/vol"; ditto "${v#*:}" "$W/vol"; umount "$W/vol"
  done
  # what the Mac mounted by itself while the volumes were made, and may be looking through
  diskutil unmountDisk force "$C" >/dev/null; diskutil unmountDisk force "$DEV" >/dev/null
  hdiutil detach "$DEV" >/dev/null; DEV=
  before=$(shasum -a 256 "$W/in/mac.img")
  bash "$L/export.sh" "$W/in" "$W/layers"
  [ "$before" = "$(shasum -a 256 "$W/in/mac.img")" ] || { echo "export.sh changed the disk it was given" >&2; exit 1; }
else
  mkdir -p "$W/layers/change"; pack() { python3 -B "$L/layers.py" pack "$@"; }
  pack "$W/layers/10-system.tar" --tree "$S=" --skip Library --skip private --skip Users --skip Applications \
    --tree "$P/Cryptexes=System/Volumes/Preboot/Cryptexes"
  pack "$W/layers/20-data.tar" --tree "$D/Library=Library" --tree "$D/private=private" --tree "$D/Users=Users" --tree "$D/Applications=Applications"
  put "$W/motd" 'xnulinux: this macOS has layer 2'; put "$W/layer-2.txt" 'layer 2 was here'
  pack "$W/layers/30-xnulinux.tar" --whiteout Library/LaunchDaemons/xnulinux.preboot.plist
  pack "$W/layers/change/40-change.tar" --whiteout System/Applications/Chess.app --tree "$W/motd=private/etc/motd" --tree "$W/layer-2.txt=Applications/layer-2.txt"
  cp "$W/in/trustcache.bin" "$W/layers/"
fi

# ---- the disks
attach() {	# attach IMG ro|rw
  local p
  if [ "$OS" = Linux ]; then
    DEV=$(losetup --show -fP "$1"); fsck.hfsplus -fn "${DEV}p1"; mount -t hfsplus -o "$2,force" "${DEV}p1" "$M"
  else
    DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$1" | awk 'NR == 1 {print $1}')
    p=$(diskutil list "$DEV" | awk '/Apple_HFS/ {print $NF}')
    fsck_hfs -fn "/dev/$p"
    if [ "$2" = ro ]; then mount -t hfs -o rdonly,nobrowse,owners "/dev/$p" "$M"; else mount -t hfs -o nobrowse,owners "/dev/$p" "$M"; fi
  fi
}
bash "$L/disk.sh" new "$W/one" "$W/layers"
attach "$W/one/mac.img" rw
is bin/bash shell; is etc/hosts hosts; is System/Applications/Chess.app/Contents/Info chess; is "Library/$CAFE" composed
is System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/cache cache; gone Library/LaunchDaemons/xnulinux.preboot.plist
[ -u "$M/bin/sh" ] || { echo "bin/sh is not setuid" >&2; exit 1; }
# shellcheck disable=SC2012
[ "$(ls -ldn "$M/Users/someone" | awk '{print $3 ":" $4}')" = 501:20 ] || { echo "the home is not its user's" >&2; exit 1; }
put "$M/Users/someone/thesis" 'years of work'; put "$M/Applications/Editor.app/Info" installed; put "$M/private/etc/hosts" mine
detach

mine() { is Users/someone/thesis 'years of work'; is Applications/Editor.app/Info installed; is private/etc/hosts mine; is private/var/db/SystemKey key; }
bash "$L/disk.sh" update "$W/one" "$W/two" "$W/layers" "$W/layers/change/40-change.tar"
attach "$W/two/mac.img" ro
mine; gone System/Applications/Chess.app; is private/etc/motd 'xnulinux: this macOS has layer 2'; is Applications/layer-2.txt 'layer 2 was here'
detach
bash "$L/disk.sh" update "$W/two" "$W/three" "$W/layers"
attach "$W/three/mac.img" ro
mine; gone Applications/layer-2.txt; is private/etc/motd ''; is System/Applications/Chess.app/Contents/Info chess
detach
for d in one two three; do
  g=$(python3 -B "$L/layers.py" volume "$W/$d/mac.img")
  [ "$(cat "$W/$d/mac.conf")" = "$(printf 'ROOT_UUID=%s\nBOOT_UUID=%s\nMACOS=27.3' "$g" "$g")" ] && [ -s "$W/$d/trustcache.bin" ] ||
    { echo "$d/mac.conf:" >&2; cat "$W/$d/mac.conf" >&2; exit 1; }
done
echo "macOS layers on $OS: ok"
