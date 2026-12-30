#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# A trial, on the Mac, in macOS, as the usual user: does macOS log a user in whose home is on an APFS partition of its own,
# and is the home still whole when the system's disk below it is replaced by another? For a macOS that comes with the
# image of a bootc system and is replaced as a whole, while the user's partition stays.
#   home-partition.sh               the whole trial: five starts of a virtual machine, some minutes each
#     --work DIR (~/xnulinux-mac)   prepare.sh's work directory, with the virtual machine it installed
#     --ways "control volume users" which of them. control: the home where it always is, to see that the login works at all.
#                                   volume: the home is /Volumes/XnuHome/xnu. users: the partition is mounted over /Users
#     --watch                       with the virtual machine's window (else without; nothing has to be clicked)
#     --keep                        the trial's virtual machines are not deleted at the end
# For each way but control: a clone of that virtual machine gets one more partition with the home, and logs in (first);
# then a second clone, a system that knows nothing of the first, gets that partition, and logs in (second).
#
# It changes nothing but DIR/home-trial and virtual machines of its own (home-trial-*), clones, which take little room. The
# virtual machine prepare.sh installed is read, never started; the Mac's own macOS and any mac.img in use are not touched.
# sudo: the files in the clones' disks are root's. The result: DIR/home-trial/summary.txt, and what it is from beside it.
# (bash 3.2, as macOS has it)
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd); R=$(cd "$D/../../.." && pwd)
WORK=$HOME/xnulinux-mac; WAYS="control volume users"; WATCH=; KEEP=; GB=16; WAIT=${WAIT:-600}
die() { echo "home-partition.sh: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
while [ $# -gt 0 ]; do
  case $1 in
    --work|--ways) [ $# -ge 2 ] && [ -n "$2" ] || die "$1 takes a value"; if [ "$1" = --work ]; then WORK=$2; else WAYS=$2; fi; shift 2 ;;
    --watch) WATCH=1; shift ;;
    --keep) KEEP=1; shift ;;
    *) sed -n '3,18p' "$0" >&2; exit 2 ;;
  esac
done
for w in $WAYS; do case $w in control|volume|users) ;; *) die "--ways $w: control, volume, users" ;; esac; done
[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] || die "this runs in macOS, on a Mac with Apple silicon"
[ "$(id -u)" != 0 ] || die "as the usual user, not root: it asks for sudo itself"
[ -d "$WORK" ] || die "no $WORK: tools/asahi/mac/prepare.sh makes it (--work)"
WORK=$(cd "$WORK" && pwd); export TART_HOME=$WORK/tart TART_NO_AUTO_PRUNE=1
BASE=$TART_HOME/vms/xnulinux
[ -e "$WORK/installed" ] && [ -s "$BASE/disk.img" ] || die "no installed virtual machine in $BASE: tools/asahi/mac/prepare.sh makes it"
TART=$(command -v tart || true); [ -n "$TART" ] || TART=$WORK/tart.app/Contents/MacOS/tart
[ -x "$TART" ] || die "no tart, not in $WORK either"
[ "$(df -k "$WORK" | awk 'NR == 2 { print int($4 / 1048576) }')" -ge 40 ] || die "$WORK: 40 GB free are wanted"
if grep -qF "$TART_HOME/vms/" <<< "$(hdiutil info)"; then die "a disk of $TART_HOME is attached: hdiutil detach it first"; fi
for w in $WAYS; do for n in 1 2; do
  [ ! -e "$TART_HOME/vms/home-trial-$w-$n" ] || die "home-trial-$w-$n is there from an earlier run (--keep?): TART_HOME=$TART_HOME $TART delete home-trial-$w-$n"
done; done
O=$WORK/home-trial
if [ -e "$O" ]; then mv "$O" "$O.$(date +%Y%m%d-%H%M%S)"; fi	# an earlier run's results stay
mkdir "$O"

DEV=; MOUNTED=; VM=; RUN=; MADE=; SUDO=
release() {	# release [-force]: what this run has mounted and attached
  local m; for m in $MOUNTED; do diskutil unmount ${1:+force} "$O/$m" > /dev/null || return 1; done; MOUNTED=
  [ -z "$DEV" ] || hdiutil detach "$DEV" ${1:-} > /dev/null || return 1; DEV=
}
cleanup() {
  [ -z "$RUN" ] || { "$TART" stop "$VM" > /dev/null 2>&1; kill "$RUN" 2>/dev/null; }
  release -force 2>/dev/null || echo "still attached: $DEV (hdiutil detach $DEV -force)" >&2
  [ -z "$SUDO" ] || kill "$SUDO" 2>/dev/null
  if [ -n "$MADE" ] && [ -z "$KEEP" ] && [ -z "$DEV" ]; then for v in $MADE; do "$TART" delete "$v" > /dev/null 2>&1; done; fi
  return 0
}
echo "Clones of $BASE are changed and started here, in $TART_HOME. Your password is for the files in their disks."
sudo -v
( while kill -0 $$ 2>/dev/null; do sudo -n -v 2>/dev/null || exit 0; sleep 50; done ) &
SUDO=$!; trap cleanup EXIT; trap 'exit 1' INT TERM

attach() {	# attach VM: $DEV, its disk
  DEV=$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$TART_HOME/vms/$1/disk.img" | awk '/GUID_partition_scheme/ { print $1; exit }')
  [ -n "$DEV" ] || die "the disk of $1 did not attach"; sleep "${SETTLE:-3}"	# the containers' disks appear after the attach returns
}
vol() {	# vol NAME PARTITION: the volume NAME of the container on that partition of $DEV
  local v; for v in $(diskutil list | awk '/APFS Volume/ { print $NF }'); do
    diskutil info "$v" > "$O/info"
    if grep -q "APFS Physical Store: *${DEV#/dev/}s$2\$" "$O/info" && grep -q "Volume Name: *$1\$" "$O/info"; then echo "$v"; return; fi
  done
  echo "home-partition.sh: no volume $1 on ${DEV}s$2" >&2; return 1
}
mnt() {	# mnt VOLUME DIRECTORY [readOnly]
  mkdir -p "$O/$2"; diskutil unmount "$1" > /dev/null 2>&1 || true	# (diskutil may have mounted it by itself, elsewhere)
  diskutil mount ${3:+"$3"} -mountPoint "$O/$2" "$1" > /dev/null; MOUNTED="$2 $MOUNTED"
  [ -n "${3:-}" ] || sudo -n diskutil enableOwnership "$O/$2" > /dev/null
}
new_vm() { "$TART" clone xnulinux "$1"; MADE="$MADE $1"; }
fill() {	# fill VM WAY PHASE [PARTITION]: the user, the home and the trial's jobs, into the disk of VM
  local data sys home=- id=-
  attach "$1"; data=$(vol Data 2); sys=$(vol "Macintosh HD" 2); mnt "$data" data; mnt "$sys" sys readOnly
  sudo -n python3 "$R/tools/hosted/gui-user.py" "$O/data" "$O/sys/System/Library/User Template"
  if [ -n "${4:-}" ]; then
    [ "$3" != first ] || diskutil apfs create "${DEV}s$4" XnuHome > /dev/null
    sleep "${SETTLE:-2}"; home=$(vol XnuHome "$4"); id=$(diskutil info "$home" | awk '/Volume UUID:/ { print $3 }'); mnt "$home" home; home=$O/home
  fi
  sudo -n python3 "$D/prepare-data.py" "$O/data" "$home" "$2" "$3" "$TOKEN" "$id" "$WAIT"
  sync; release
}
start() {	# start VM NAME: until it shuts itself down; what it wrote is in $O/NAME
  local n=0 data
  VM=$1; if [ -n "$WATCH" ]; then "$TART" run "$1" > "$O/$2.tart" 2>&1 & else "$TART" run --no-graphics "$1" > "$O/$2.tart" 2>&1 & fi
  RUN=$!
  while kill -0 "$RUN" 2>/dev/null; do
    if [ $n -ge $((WAIT + 300)) ]; then echo "$1 does not shut down: stopped"; "$TART" stop "$1" > /dev/null 2>&1 || true; sleep 5; kill "$RUN" 2>/dev/null || true; break; fi
    sleep 1; n=$((n + 1))
  done
  wait "$RUN" || true; RUN=; echo "ran for $n s"
  attach "$1"; data=$(vol Data 2); mnt "$data" data
  mkdir "$O/$2"; sudo -n cp -R "$O/data/Library/xnutrial/out/." "$O/$2/"; sudo -n chown -R "$(id -u)" "$O/$2"; release
}
got() { sed -n "s/^$2=//p" "$O/$1/agent.txt" 2>/dev/null | head -1; }
verdict() {	# verdict NAME HOME VOLUME
  local n=$1 bad='' k
  if [ ! -e "$O/$n/agent-done" ]; then echo "FAIL  $n: no login"
  else
    [ "$(got "$n" home)" = "$2" ] || bad="$bad home=$(got "$n" home)"
    [ "$(got "$n" volume)" = "$3" ] || bad="$bad volume=$(got "$n" volume)"
    [ "$(got "$n" owner)" = 501 ] || bad="$bad owner=$(got "$n" owner)"
    for k in desktop file mode xattr link defaults keychain; do [ "$(got "$n" $k)" = yes ] || bad="$bad $k=$(got "$n" $k)"; done
    [ "$(got "$n" assistant)" = no ] || bad="$bad SetupAssistant"
    if [ -n "$bad" ]; then echo "FAIL  $n:$bad"; else echo "ok    $n: logged in, home $2 on the volume $3, everything in it as it should be"; fi
  fi
  if [ -s "$O/$n/timeline" ]; then sed 's/^/        /' "$O/$n/timeline"; else echo "        the trial's own job did not run"; fi
}

for w in $WAYS; do
  TOKEN=$w-$(uuidgen)
  step "$w: a system with the home in place"
  new_vm "home-trial-$w-1"; DISK1=$TART_HOME/vms/home-trial-$w-1/disk.img
  if [ "$w" = control ]; then fill "home-trial-$w-1" "$w" first; start "home-trial-$w-1" "$w-first"; verdict "$w-first" /Users/xnu Data | tee -a "$O/summary.txt"; continue; fi
  P=$(python3 "$D/homepart.py" add "$DISK1" "$GB"); fill "home-trial-$w-1" "$w" first "${P%% *}"; start "home-trial-$w-1" "$w-first"
  H=/Users/xnu; [ "$w" = users ] || H=/Volumes/XnuHome/xnu
  verdict "$w-first" "$H" XnuHome | tee -a "$O/summary.txt"
  [ -e "$O/$w-first/agent-done" ] || { echo "      $w-second: not tried" | tee -a "$O/summary.txt"; continue; }
  step "$w: another system's disk, with that partition"
  new_vm "home-trial-$w-2"; P=$(python3 "$D/homepart.py" carry "$TART_HOME/vms/home-trial-$w-2/disk.img" "$DISK1")
  fill "home-trial-$w-2" "$w" second "${P%% *}"; start "home-trial-$w-2" "$w-second"
  verdict "$w-second" "$H" XnuHome | tee -a "$O/summary.txt"
done
rm -f "${O:?}/info"
tar -C "$WORK" -czf "$WORK/home-trial.tar.gz" home-trial
step "the result"; cat "$O/summary.txt"
echo; echo "to send back: the lines above, and where one says FAIL $WORK/home-trial.tar.gz (the virtual machine's logs, nothing of this Mac's)"
