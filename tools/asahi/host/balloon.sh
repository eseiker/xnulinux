#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the host, as root (run.sh starts it, but for a carve-out; BALLOON=off there: not): the size of the balloon (xnu.ko's
# balloon_mb, kexts/XnuBalloon) every 2 s while xnu.ko is loaded. What neither system needs now is Linux's, but for the
# headroom the hosted system keeps: of the host's MemAvailable and what the hosted system has spare (balloon_spare_mb: its
# free, inactive and speculative pages, which it reports as it asks for the size) together a quarter, and no more than
# BALLOON_KEEP_PCT (10) percent of the host's MemTotal. Linux comes first, since it kills programs where it runs out, and
# the hosted system compresses memory. A MiB lent moves a MiB from the one to the other, so what the hosted system has
# spare past its headroom is lent more, and what it lacks taken back; within a twentieth of the two together the size stays
# what is lent now. The hosted system lends only what it can spare, and takes memory back when it needs it whatever the
# size (XnuBalloon.cpp): each step starts from what it lends now (balloon_lent_mb), so a size it will not reach is not
# raised further.
#   balloon.sh --once     one step (what it would write, and the write) and out
# MEMINFO (/proc/meminfo) and XNU_PARAMS (/sys/module/xnu/parameters): other files to read and write, for the tests.
set -euo pipefail
MEMINFO=${MEMINFO:-/proc/meminfo}
P=${XNU_PARAMS:-/sys/module/xnu/parameters}
KEEP_PCT=${BALLOON_KEEP_PCT:-10}

meminfo() {	# meminfo FIELD: its MiB
  local v; v=$(awk -v f="$1:" '$1 == f { print int($2 / 1024) }' "$MEMINFO")
  [ -n "$v" ] || { echo "balloon.sh: no $1 in $MEMINFO" >&2; exit 1; }
  echo "$v"
}
TOTAL=$(meminfo MemTotal); KEEP=$(( TOTAL * KEEP_PCT / 100 ))

step() {
  local avail spare lent now keep more slack target
  avail=$(meminfo MemAvailable)
  spare=$(cat "$P/balloon_spare_mb"); lent=$(cat "$P/balloon_lent_mb"); now=$(cat "$P/balloon_mb")
  keep=$(( (avail + spare) / 4 )); [ "$keep" -le "$KEEP" ] || keep=$KEEP
  more=$(( spare - keep )) slack=$(( (avail + spare) / 20 ))
  target=$lent
  if [ "$more" -gt "$slack" ] || [ "$more" -lt $(( -slack )) ]; then
    target=$(( lent + more )); [ "$target" -ge 0 ] || target=0
  fi
  [ "$target" != "$now" ] || return 0
  echo "$(date +%T) host $avail MiB available, hosted system $spare MiB spare, $lent MiB lent: balloon_mb $now -> $target"
  echo "$target" > "$P/balloon_mb"
}

if [ "${1:-}" = --once ]; then step; exit 0; fi
[ -z "${1:-}" ] || { echo "usage: balloon.sh [--once]" >&2; exit 1; }
echo "balloon.sh: the hosted system keeps a quarter of what both have spare, $KEEP MiB at most; the rest is the host's"
while [ -e "$P/balloon_mb" ]; do step; sleep 2; done
echo "balloon.sh: xnu.ko is gone"
