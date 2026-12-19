#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Asahi host, as root (run.sh starts it on a boot with fki's reservation; BALLOON=off there: not): the size of the
# balloon (xnu.ko's balloon_mb, kexts/XnuBalloon) from the host's own need, every 2 s while xnu.ko is loaded. The hosted
# system keeps all its memory while the host has enough: the host borrows only when its MemAvailable falls below
# BALLOON_LOW_PCT (4) percent of its MemTotal, as much as brings it back to the middle of the band, and gives back what
# it has above BALLOON_HIGH_PCT (10) percent the same way (on 32 GiB: 1311 and 3277 MiB). Inside the band the size stays what is lent now. The hosted system lends only what
# it can spare, and takes memory back when it needs it whatever the size (XnuBalloon.cpp): balloon_lent_mb is what it
# lends, and each step starts from there, so a size it will not reach is not raised further.
#   balloon.sh --once     one step (what it would write, and the write) and out
# MEMINFO (/proc/meminfo) and XNU_PARAMS (/sys/module/xnu/parameters): other files to read and write, for the tests.
set -euo pipefail
MEMINFO=${MEMINFO:-/proc/meminfo}
P=${XNU_PARAMS:-/sys/module/xnu/parameters}
LOW_PCT=${BALLOON_LOW_PCT:-4}; HIGH_PCT=${BALLOON_HIGH_PCT:-10}
[ "$LOW_PCT" -lt "$HIGH_PCT" ] ||
  { echo "balloon.sh: BALLOON_LOW_PCT ($LOW_PCT) has to be below BALLOON_HIGH_PCT ($HIGH_PCT)" >&2; exit 1; }
TOTAL=$(awk '$1 == "MemTotal:" { print int($2 / 1024) }' "$MEMINFO")
[ -n "$TOTAL" ] || { echo "balloon.sh: no MemTotal in $MEMINFO" >&2; exit 1; }
LOW=$(( TOTAL * LOW_PCT / 100 )); HIGH=$(( TOTAL * HIGH_PCT / 100 )); MID=$(( (LOW + HIGH) / 2 ))

step() {
  local avail lent target now
  avail=$(awk '$1 == "MemAvailable:" { print int($2 / 1024) }' "$MEMINFO")
  [ -n "$avail" ] || { echo "balloon.sh: no MemAvailable in $MEMINFO" >&2; exit 1; }
  lent=$(cat "$P/balloon_lent_mb"); now=$(cat "$P/balloon_mb")
  if [ "$avail" -lt "$LOW" ]; then target=$(( lent + MID - avail ))
  elif [ "$avail" -gt "$HIGH" ]; then target=$(( lent - (avail - MID) )); [ "$target" -ge 0 ] || target=0
  else target=$lent; fi
  [ "$target" != "$now" ] || return 0
  echo "$(date +%T) host MemAvailable $avail MiB, $lent MiB lent: balloon_mb $now -> $target"
  echo "$target" > "$P/balloon_mb"
}

if [ "${1:-}" = --once ]; then step; exit 0; fi
[ -z "${1:-}" ] || { echo "usage: balloon.sh [--once]" >&2; exit 1; }
echo "balloon.sh: the host keeps $LOW to $HIGH MiB available ($LOW_PCT to $HIGH_PCT% of $TOTAL); the rest is the hosted system's"
while [ -e "$P/balloon_mb" ]; do step; sleep 2; done
echo "balloon.sh: xnu.ko is gone"
