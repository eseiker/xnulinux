#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Asahi host, as root (run.sh starts it on a boot with fki's reservation; BALLOON=off there: not): the size of the
# balloon (xnu.ko's balloon_mb, kexts/XnuBalloon) every 2 s while xnu.ko is loaded, so that the two systems keep alike
# headroom: the host's MemAvailable and what the hosted system has spare (balloon_spare_mb: its free, inactive and
# speculative pages, which it reports as it asks for the size). A MiB lent moves a MiB from the one to the other, so
# half the difference is lent more, or taken back; while they are within BALLOON_SLACK_PCT (5) percent of the host's
# MemTotal of each other the size stays what is lent now. The hosted system lends only what it can spare, and takes
# memory back when it needs it whatever the size (XnuBalloon.cpp): each step starts from what it lends now
# (balloon_lent_mb), so a size it will not reach is not raised further.
#   balloon.sh --once     one step (what it would write, and the write) and out
# MEMINFO (/proc/meminfo) and XNU_PARAMS (/sys/module/xnu/parameters): other files to read and write, for the tests.
set -euo pipefail
MEMINFO=${MEMINFO:-/proc/meminfo}
P=${XNU_PARAMS:-/sys/module/xnu/parameters}
SLACK_PCT=${BALLOON_SLACK_PCT:-5}

meminfo() {	# meminfo FIELD: its MiB
  local v; v=$(awk -v f="$1:" '$1 == f { print int($2 / 1024) }' "$MEMINFO")
  [ -n "$v" ] || { echo "balloon.sh: no $1 in $MEMINFO" >&2; exit 1; }
  echo "$v"
}
TOTAL=$(meminfo MemTotal); SLACK=$(( TOTAL * SLACK_PCT / 100 ))

step() {
  local avail spare lent now diff target
  avail=$(meminfo MemAvailable)
  spare=$(cat "$P/balloon_spare_mb"); lent=$(cat "$P/balloon_lent_mb"); now=$(cat "$P/balloon_mb")
  diff=$(( spare - avail ))
  if [ "$diff" -gt "$SLACK" ] || [ "$diff" -lt $(( -SLACK )) ]; then
    target=$(( lent + diff / 2 )); [ "$target" -ge 0 ] || target=0
  else target=$lent; fi
  [ "$target" != "$now" ] || return 0
  echo "$(date +%T) host $avail MiB available, hosted system $spare MiB spare, $lent MiB lent: balloon_mb $now -> $target"
  echo "$target" > "$P/balloon_mb"
}

if [ "${1:-}" = --once ]; then step; exit 0; fi
[ -z "${1:-}" ] || { echo "usage: balloon.sh [--once]" >&2; exit 1; }
echo "balloon.sh: the host's headroom and the hosted system's kept alike, within $SLACK MiB"
while [ -e "$P/balloon_mb" ]; do step; sleep 2; done
echo "balloon.sh: xnu.ko is gone"
