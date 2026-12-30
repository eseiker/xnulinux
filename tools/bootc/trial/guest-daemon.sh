#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the trial's virtual machine (home-partition.sh puts it there), as root from launchd at boot: sees to it that the home's
# partition is mounted, writes down when and by whom, waits for the login's report (guest-agent.sh), and shuts down.
T=${XNUTRIAL:-/Library/xnutrial}; O=$T/out; . "$T/env"	# WAY, HOME_UUID, WAIT
exec 2>> "$O/daemon.err"
boot=$(sysctl -n kern.boottime | sed 's/^{ sec = \([0-9]*\).*/\1/')
say() { echo "$(( $(date +%s) - boot ))s $*" >> "$O/timeline"; }
where() { mount | awk -v d="$dev" '$1 == d { sub(/^[^ ]* on /, ""); print }'; }	# where the partition is mounted, and how
say "launchd started this job"
if [ "$WAY" != control ]; then
  dev=; n=0
  while [ $n -lt 60 ]; do
    [ -n "$dev" ] || { dev=$(diskutil info "$HOME_UUID" | awk '/Device Node:/ { print $3 }'); [ -z "$dev" ] || say "the partition's volume is there: $dev"; }
    [ -z "$dev" ] || [ -z "$(where)" ] || { say "mounted by the system: $(where)"; break; }
    # what the system does by itself has three seconds; then this job does it
    if [ -n "$dev" ] && [ $n -ge 6 ]; then
      case $WAY in
        users) mount -t apfs "$dev" /System/Volumes/Data/Users 1>&2 || mount -t apfs "$dev" /Users 1>&2 ;;
        *) diskutil mount "$dev" 1>&2 ;;
      esac
      [ -z "$(where)" ] || { say "mounted by this job: $(where)"; break; }
    fi
    sleep 0.5; n=$((n + 1))
  done
  if [ -z "$dev" ] || [ -z "$(where)" ]; then say "NOT mounted"
  else case $(where) in *noowners*) diskutil enableOwnership "$dev" 1>&2; say "owners turned on: $(where)" ;; esac; fi
fi
n=0; in=
while [ $n -lt "$WAIT" ] && [ ! -e "$O/agent-done" ]; do
  [ -n "$in" ] || { in=$(ps -axo pid,user,comm | awk '$3 ~ /\/Finder$|\/Dock$/ { print $2; exit }'); [ -z "$in" ] || say "the desktop is up for $in"; }
  sleep 1; n=$((n + 1))
done
if [ -e "$O/agent-done" ]; then say "the login's report is there"; else say "no report from a login in $WAIT s"; fi
{ sw_vers; echo; mount; echo; diskutil list; echo; diskutil apfs list; echo; ls -la /Users/ /Volumes; echo; stat -f '%Su %N' /dev/console
  echo; ps -axo lstart,user,comm | grep -E 'loginwindow|Finder|Dock|Setup|WindowServer'; } > "$O/state.txt" 2>&1
log show --last boot --style compact --predicate 'process == "loginwindow" OR process == "diskarbitrationd" OR process == "opendirectoryd"' > "$O/log.all" &
p=$!; n=0; while kill -0 $p 2>/dev/null && [ $n -lt 60 ]; do sleep 1; n=$((n + 1)); done; kill $p 2>/dev/null
tail -n 3000 "$O/log.all" > "$O/log.txt"; rm -f "$O/log.all"
say "shutting down"; sync; shutdown -h now
