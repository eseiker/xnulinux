#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the trial's virtual machine, as the user, from launchd at login: what the user's session finds in its home. PHASE first:
# leaves things there. PHASE second, on another system's disk with the first one's partition: looks whether they are there.
T=${XNUTRIAL:-/Library/xnutrial}; O=$T/out; . "$T/env"	# WAY, PHASE, TOKEN
exec 2>> "$O/agent.err"
put() { echo "$1=$2" >> "$O/agent.txt"; }
yes() { if "$@" > /dev/null; then echo yes; else echo no; fi; }
limited() {	# limited SECONDS COMMAND...: a command that asks something on the screen would wait for ever
  local n=$(($1 * 5)) p; shift
  "$@" & p=$!
  while kill -0 $p 2>/dev/null; do n=$((n - 1)); [ $n -gt 0 ] || { kill $p; return 124; }; sleep 0.2; done
  wait $p
}
same() { [ "$1" = "$TOKEN" ]; }
put user "$(id -un)"; put home "$HOME"
put record "$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')"
dev=$(df -P "$HOME" | awk 'NR == 2 { print $1 }')
put volume "$(diskutil info "$dev" | awk -F': *' '/Volume Name:/ { print $2; exit }')"
put owner "$(stat -f %u "$HOME")"
put mount "$(mount | awk -v d="$dev" '$1 == d { sub(/^[^ ]* on /, ""); print; exit }')"
K=$HOME/xnutrial
if [ "$PHASE" = first ]; then
  mkdir -p "$K"; echo "$TOKEN" > "$K/file"; chmod 640 "$K/file"; xattr -w org.xnulinux.trial "$TOKEN" "$K/file"; ln -s file "$K/link"
  defaults write org.xnulinux.trial token "$TOKEN"
  limited 20 security add-generic-password -a xnutrial -s org.xnulinux.trial -w "$TOKEN"
fi
put file "$(yes same "$(cat "$K/file")")"
put mode "$(yes [ "$(stat -f '%u %Lp' "$K/file")" = "$(id -u) 640" ])"
put xattr "$(yes same "$(xattr -p org.xnulinux.trial "$K/file")")"
put link "$(yes same "$(cat "$K/link")")"
put defaults "$(yes same "$(defaults read org.xnulinux.trial token)")"
put keychain "$(yes same "$(limited 20 security find-generic-password -a xnutrial -s org.xnulinux.trial -w)")"
n=0
while [ $n -lt 120 ]; do
  if pgrep -x -u "$(id -u)" Dock > /dev/null && pgrep -x -u "$(id -u)" Finder > /dev/null; then break; fi
  sleep 1; n=$((n + 1))
done
put desktop "$([ $n -lt 120 ] && echo yes || echo no)"
sleep "${SETTLE:-10}"	# what the desktop does in its first seconds
put assistant "$(yes pgrep -x 'Setup Assistant')"
sync; : > "$O/agent-done"
