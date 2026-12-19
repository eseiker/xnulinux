#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/host/balloon.sh --once over a stand-in /proc/meminfo and xnu.ko's parameters: half the difference between
# the hosted system's spare memory and the host's MemAvailable lent more or taken back, from what is lent now; the size
# held at what is lent while they are within the slack (5% of 20480 MiB: 1024).
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/asahi/host/balloon.sh
P=$T/params; mkdir -p "$P"; export MEMINFO=$T/meminfo XNU_PARAMS=$P
state() {	# state AVAILABLE_MIB SPARE_MIB LENT_MIB SIZE_MIB
  printf 'MemTotal:       %d kB\nMemAvailable:   %d kB\n' $((20480 * 1024)) $(($1 * 1024)) > "$MEMINFO"
  echo "$2" > "$P/balloon_spare_mb"; echo "$3" > "$P/balloon_lent_mb"; echo "$4" > "$P/balloon_mb"
}
step() { /bin/bash "$T/repo/tools/asahi/host/balloon.sh" --once > "$T/out" 2>&1; }
size() { [ "$(cat "$P/balloon_mb")" = "$1" ]; }

state 3000 3500 0 0; step
check 'headroom alike within the slack: nothing lent' size 0
check '... and nothing written about it' not test -s "$T/out"

state 1000 9000 0 0; step
check 'the hosted system with more to spare lends half the difference' size 4000
check '... and it says so' grep -q 'balloon_mb 0 -> 4000' "$T/out"

state 2000 6000 1000 4000; step
check 'from what is lent now, not from the size asked before' size 3000

state 5000 5600 3000 3000; step
check 'alike again: the size held' size 3000

state 4500 4000 3000 4000; step
check 'within the slack while the system stopped short: held at what is lent' size 3000

state 9000 1000 3000 3000; step
check 'the host with more: half the difference taken back, down to nothing' size 0

state 9000 5000 3000 3000; step
check '... and no more than half of it (4000 apart)' size 1000

printf 'MemTotal: 1 kB\n' > "$MEMINFO"; step; s=$?
check 'a meminfo without MemAvailable stops it with a message' test $s != 0
check '... naming the file' grep -q "no MemAvailable in $MEMINFO" "$T/out"
printf 'MemAvailable: 1 kB\n' > "$MEMINFO"; step
check 'one without MemTotal too' grep -q "no MemTotal in $MEMINFO" "$T/out"
finish
