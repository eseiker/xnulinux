#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/host/balloon.sh --once over a stand-in /proc/meminfo and xnu.ko's parameters: the hosted system keeps a
# quarter of what both have spare, a tenth of the host's 20480 MiB (2048) at most, and lends the rest, from what is lent
# now; the size held at what is lent while it is within a twentieth of the two together.
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/asahi/host/balloon.sh
P=$T/params; mkdir -p "$P"; export MEMINFO=$T/meminfo XNU_PARAMS=$P
state() {	# state AVAILABLE_MIB SPARE_MIB LENT_MIB SIZE_MIB
  printf 'MemTotal:       %d kB\nMemAvailable:   %d kB\n' $((20480 * 1024)) $(($1 * 1024)) > "$MEMINFO"
  echo "$2" > "$P/balloon_spare_mb"; echo "$3" > "$P/balloon_lent_mb"; echo "$4" > "$P/balloon_mb"
}
step() { /bin/bash "$T/repo/tools/asahi/host/balloon.sh" --once > "$T/out" 2>&1; }
size() { [ "$(cat "$P/balloon_mb")" = "$1" ]; }

state 9000 2100 0 0; step
check 'the hosted system at its headroom: nothing lent' size 0
check '... and nothing written about it' not test -s "$T/out"

state 9000 7000 1000 1000; step
check 'an idle hosted system lends all but its headroom, though the host has more' size 5952
check '... and it says so' grep -q 'balloon_mb 1000 -> 5952' "$T/out"

state 9000 6000 2000 5952; step
check 'from what is lent now, not from the size asked before' size 5952

state 200 3000 5000 5000; step
check 'a host that runs out has three quarters of what both have' size 7200

state 2400 800 7200 7200; step
check '... and keeps them: the size held' size 7200

state 2350 850 7100 7200; step
check 'near it while the system stopped short: held at what is lent' size 7100

state 9000 500 3000 3000; step
check 'the hosted system short of its headroom: taken back' size 1452

state 9000 500 1000 1000; step
check '... down to nothing lent' size 0

printf 'MemTotal: 1 kB\n' > "$MEMINFO"; step; s=$?
check 'a meminfo without MemAvailable stops it with a message' test $s != 0
check '... naming the file' grep -q "no MemAvailable in $MEMINFO" "$T/out"
printf 'MemAvailable: 1 kB\n' > "$MEMINFO"; step
check 'one without MemTotal too' grep -q "no MemTotal in $MEMINFO" "$T/out"
finish
