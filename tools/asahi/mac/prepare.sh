#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Mac, in macOS, as the usual user: everything the hosted system needs that only a Mac can make, in one directory
# to carry to the Linux side (tools/asahi/xnulinux setup --from DIR takes it from there).
#   prepare.sh --out DIR            DIR: new, on a drive Linux reads (exFAT); or anywhere, to be copied to Linux later
#     --work DIR   (~/xnulinux-mac) where it is all made: APFS, 100 GB free. Kept, so that a run that was stopped goes on
#                  where it was; it can be deleted when the Linux side has started once
#     --ipsw FILE  macOS's restore image, when it is on this Mac already (else downloaded from Apple, about 20 GB)
#     --disk FILE  the disk of a macOS virtual machine installed already (~/.tart/vms/NAME/disk.img), of the kit's macOS
#     --metal DIR|none   XnuCpuMetal.bundle built here (else the latest release's); none: no Metal in the hosted system
#   prepare.sh --check              what this Mac has and lacks for it, and nothing else
#
# What is in DIR afterwards:
#   mac.tar          mac.img, the hosted system's disk: macOS installed by Apple's own installer in a virtual machine
#                    (tart), then scripts/mk-macvm-disk.sh
#   mac.conf         the UUIDs of its volumes, its macOS
#   trustcache.bin   that macOS's static trust cache
#   kernelcache      that macOS's kernelcache.release.vma2, unpacked: the Linux side links Apple's kexts from it
#   SHA256SUMS       written last: without it the directory is not whole
# All of it is Apple's, from the user's own download, for this user's own machines: none of it goes into the repository,
# a release or an artifact.
#
# This Mac's own macOS is not touched, and nothing is taken from it: every file this writes is in the work directory or
# DIR, no partition or volume of the Mac is changed, nothing is installed. sudo is for the files of the disk image, which
# are root's (scripts/mk-macvm-disk.sh mounts the image under the work directory).
# (bash 3.2, as macOS has it)
set -euo pipefail
R=$(cd "$(dirname "$0")/../../.." && pwd)
WORK=$HOME/xnulinux-mac; OUT=; IPSW=; DISK=; METAL=; CHECK=
RELEASES=https://github.com/${XNULINUX_REPO:-AFK-surf/xnulinux}/releases/latest/download
die() { echo "prepare.sh: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
while [ $# -gt 0 ]; do
  case $1 in
    --check) CHECK=1; shift ;;
    --out|--work|--ipsw|--disk|--metal)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 takes a value"
      case $1 in --out) OUT=$2 ;; --work) WORK=$2 ;; --ipsw) IPSW=$2 ;; --disk) DISK=$2 ;; --metal) METAL=$2 ;; esac; shift 2 ;;
    *) sed -n '3,12p' "$0" >&2; exit 2 ;;
  esac
done
macos() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$R/scripts/apple-kc/macos.json" "$1"; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
above() { local d=$1; while [ ! -e "$d" ]; do d=$(dirname "$d"); done; echo "$d"; }	# the nearest directory there is
free_gb() { df -k "$(above "$1")" | awk 'NR == 2 { print int($4 / 1048576) }'; }
fs() { diskutil info -plist "$(df "$(above "$1")" | awk 'NR == 2 { print $1 }')" | plutil -extract FilesystemType raw -o - -; }

# ---- what this Mac has
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "this part runs in macOS, on a Mac with Apple silicon"
[ "$(id -u)" != 0 ] || die "as the usual user, not root: it asks for sudo itself"
xcode-select -p > /dev/null 2>&1 || die "Apple's command line tools are not there (python3 is among them): xcode-select --install, then again"
VERSION=$(macos version); BUILD=$(macos build)
bad=0
need() { if [ "$2" -ge "$3" ]; then echo "  $1: $2 GB free"; else echo "  $1: $2 GB free, $3 wanted" >&2; bad=1; fi; }
echo "this Mac: macOS $(sw_vers -productVersion), $(sysctl -n machdep.cpu.brand_string); the hosted system's macOS: $VERSION ($BUILD)"
if [ -s "$WORK/disk/mac.img" ]; then need "$WORK" "$(free_gb "$WORK")" 5; else need "$WORK" "$(free_gb "$WORK")" 100; fi
[ "$(fs "$WORK")" = apfs ] || { echo "  $WORK is not on APFS: the disk is cloned there" >&2; bad=1; }
TART=$(command -v tart || true); [ -n "$TART" ] || TART=$WORK/tart.app/Contents/MacOS/tart
if [ -n "$DISK" ]; then echo "  the virtual machine's disk: $DISK"
elif [ -x "$TART" ]; then echo "  tart: $TART"; else echo "  tart is not there: downloaded into $WORK"; fi
if [ -n "$OUT" ]; then
  [ ! -e "$OUT/SHA256SUMS" ] || die "$OUT is there and whole already"
  need "$OUT" "$(free_gb "$OUT")" 60
  case $(fs "$OUT") in
    msdos) echo "  $OUT is on FAT32, which holds no file over 4 GB: exFAT" >&2; bad=1 ;;
    exfat) ;;
    *) echo "  $OUT is on $(fs "$OUT"), which Linux does not read as it is: copy the directory to the Linux side yourself (an exFAT drive, scp)" ;;
  esac
fi
[ -z "$IPSW" ] || [ -s "$IPSW" ] || die "--ipsw $IPSW: no such file"
[ -z "$DISK" ] || [ -s "$DISK" ] || die "--disk $DISK: no such file"
[ -z "$METAL" ] || [ "$METAL" = none ] || [ -d "$METAL/Contents" ] || die "--metal $METAL: no such bundle"
[ $bad = 0 ] || die "not on this Mac as it is (above)"
[ -z "$CHECK" ] || { echo "nothing was changed"; exit 0; }
[ -n "$OUT" ] || die "--out DIR: where the result goes"

cat <<INFO

This will, in $WORK and $OUT only:
$( [ -n "$IPSW$DISK" ] || echo "  - download macOS $VERSION's restore image from Apple (about 20 GB)" )
$( [ -n "$DISK" ] || { [ -x "$TART" ] || echo "  - download tart (github.com/openai/tart, under its own license)"; echo "  - install that macOS in a virtual machine there"; } )
  - make the hosted system's disk from a copy of the virtual machine's (your password: its files are root's)
The macOS on this Mac is not changed. The macOS that is downloaded is Apple's, under Apple's software license
(https://www.apple.com/legal/sla/), which is between you and Apple: go on only if you have read it and accept it.
INFO
printf 'Go on? [y/N] '; read -r answer || answer=
case $answer in y|Y|yes) ;; *) echo "nothing was done"; exit 1 ;; esac
mkdir -p "$WORK"; WORK=$(cd "$WORK" && pwd)
sudo -v
( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null || exit 0; sleep 50; done ) &	# the longest step is over sudo's five minutes
KEEP=$!; trap 'kill $KEEP 2>/dev/null || true' EXIT

# ---- the kernelcache, and the restore image it is in
if [ -z "$IPSW$DISK" ] && { [ ! -s "$WORK/kernelcache" ] || [ ! -e "$WORK/installed" ]; }; then
  IPSW=$WORK/$(basename "$(macos ipsw)")
  if [ ! -s "$IPSW" ]; then
    step "macOS $VERSION's restore image, from Apple"
    # (under another name until it is whole; -C -: a download that was stopped goes on)
    curl -fL --retry 5 -C - -o "$IPSW.part" "$(macos ipsw)"; mv "$IPSW.part" "$IPSW"
  fi
fi
if [ ! -s "$WORK/kernelcache" ]; then
  step "its kernelcache"
  # with a virtual machine's disk given and no image, that one file of it is read from Apple's server
  FROM=${IPSW:-$(macos ipsw)}
  python3 "$R/scripts/apple-kc/im4p.py" "$FROM" "$WORK/kernelcache.new" "$(macos member)"
  [ "$(sha "$WORK/kernelcache.new")" = "$(macos kernelcache_sha256)" ] ||
    die "the kernelcache of $FROM is not macOS $VERSION's ($BUILD), which the kernel kit is for"
  mv "$WORK/kernelcache.new" "$WORK/kernelcache"
fi

# ---- the disk
if [ ! -s "$WORK/disk/mac.img" ]; then
  if [ -z "$METAL" ]; then
    METAL=$WORK/XnuCpuMetal.bundle
    if [ ! -d "$METAL" ]; then
      step "the Metal plugin, from the latest release"
      curl -fL --retry 5 -o "$WORK/XnuCpuMetal.bundle.tar.gz" "$RELEASES/XnuCpuMetal.bundle.tar.gz"
      curl -fsSL --retry 5 -o "$WORK/SHA256SUMS" "$RELEASES/SHA256SUMS"
      ( cd "$WORK" && grep ' XnuCpuMetal.bundle.tar.gz$' SHA256SUMS | shasum -a 256 -c - ) || die "the plugin's download is damaged: again"
      tar -C "$WORK" -xzf "$WORK/XnuCpuMetal.bundle.tar.gz"
    fi
  fi
  if [ -z "$DISK" ]; then
    export TART_HOME=$WORK/tart; DISK=$TART_HOME/vms/xnulinux/disk.img
    if [ ! -e "$WORK/installed" ]; then
      if [ ! -x "$TART" ]; then
        step "tart"
        curl -fL --retry 5 -o "$WORK/tart.tar.gz" https://github.com/openai/tart/releases/latest/download/tart.tar.gz
        tar -C "$WORK" -xzf "$WORK/tart.tar.gz"; codesign --verify --deep --strict "$WORK/tart.app"
      fi
      step "macOS $VERSION, installed by Apple's installer in a virtual machine (about 15 minutes)"
      rm -rf "$TART_HOME/vms/xnulinux"	# (one whose installation was stopped)
      "$TART" create xnulinux --from-ipsw "$IPSW" ||
        die "tart did not install it. A macOS older than the one it installs often cannot: update this Mac's, or run this on another Mac"
      touch "$WORK/installed"
    fi
  fi
  step "the hosted system's disk (scripts/mk-macvm-disk.sh: some minutes)"
  GPU_ARG=GPU=$METAL; [ "$METAL" != none ] || GPU_ARG=GPU=
  env SRC="$DISK" OUT_DIR="$WORK/disk" APPS="$WORK/apps" "$GPU_ARG" bash "$R/scripts/mk-macvm-disk.sh"
fi
( . "$WORK/disk/mac.conf"; [ "$MACOS" = "$VERSION" ] ) ||
  die "the disk is $(grep MACOS "$WORK/disk/mac.conf"), and the kernel kit is for $VERSION ($WORK/disk is what was made)"

# ---- to carry over. The disk as a tar, which leaves its empty blocks out: exFAT has no files with holes
step "into $OUT"
mkdir -p "$OUT"
COPYFILE_DISABLE=1 tar -C "$WORK/disk" -cSf - mac.img | python3 -c 'import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "wb") as f:
    for b in iter(lambda: sys.stdin.buffer.read(1 << 22), b""):
        h.update(b); f.write(b)
print(h.hexdigest() + "  mac.tar")' "$OUT/mac.tar" > "$WORK/SHA256SUMS.out"
cp "$WORK/disk/mac.conf" "$WORK/disk/trustcache.bin" "$WORK/kernelcache" "$OUT/"
( cd "$OUT" && shasum -a 256 mac.conf trustcache.bin kernelcache ) >> "$WORK/SHA256SUMS.out"
cp "$WORK/SHA256SUMS.out" "$OUT/SHA256SUMS"; sync
du -sh "$OUT"
echo "done. In Linux: tools/asahi/xnulinux setup --from $(basename "$OUT") (where the drive is mounted)"
echo "$WORK can be deleted once the hosted system has started."
