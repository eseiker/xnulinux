#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/host/balloon.sh --once over a stand-in /proc/meminfo and xnu.ko's parameters: the host borrows only below
# the band (4 to 10% of MemTotal: 819 to 2048 MiB of 20480), as much as brings it to the middle (1433), gives back above it, and holds the size at what is lent inside it, each
# step from what the hosted system lends now.
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/asahi/host/balloon.sh
P=$T/params; mkdir -p "$P"; export MEMINFO=$T/meminfo XNU_PARAMS=$P
state() {	# state AVAILABLE_MIB LENT_MIB SIZE_MIB
  printf 'MemTotal:       %d kB\nMemAvailable:   %d kB\n' $((20480 * 1024)) $(($1 * 1024)) > "$MEMINFO"
  echo "$2" > "$P/balloon_lent_mb"; echo "$3" > "$P/balloon_mb"
}
step() { /bin/bash "$T/repo/tools/asahi/host/balloon.sh" --once > "$T/out" 2>&1; }
size() { [ "$(cat "$P/balloon_mb")" = "$1" ]; }

state 8000 0 0; step
check 'with plenty available and nothing lent the hosted system keeps everything' size 0
check '... and nothing is written about it' not test -s "$T/out"

state 600 0 0; step
check 'below the band the host asks for what brings it to the middle (1433 - 600)' size 833
check '... and says so' grep -q 'balloon_mb 0 -> 833' "$T/out"

state 700 1000 1833; step
check 'still below while 1000 MiB are lent: from what is lent, not from the size asked before' size 1733

state 1500 1600 1733; step
check 'inside the band the size is held at what is lent (the system stopped short of it)' size 1600

state 5000 1600 1600; step
check 'above the band the host gives back what it has above the middle' size 0

state 2500 3000 3000; step
check '... and only that much' size 1933

BALLOON_LOW_PCT=10 BALLOON_HIGH_PCT=4 step; s=$?
check 'a band upside down is refused' test $s != 0
check '... saying why' grep -q 'has to be below' "$T/out"

printf 'MemTotal: 1 kB\n' > "$MEMINFO"; step; s=$?
check 'a meminfo without MemAvailable stops it with a message' test $s != 0
check '... naming the file' grep -q "no MemAvailable in $MEMINFO" "$T/out"

printf 'MemAvailable: 1 kB\n' > "$MEMINFO"; step; s=$?
check 'one without MemTotal too' grep -q "no MemTotal in $MEMINFO" "$T/out"
finish
