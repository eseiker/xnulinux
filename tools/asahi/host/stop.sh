#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Asahi host itself, as root: end the hosted system run.sh started, unload its modules, and give the kernel's
# firmware path back. Linux has the hosted system's memory again.
set -uo pipefail
H=$(cd "$(dirname "$0")" && pwd)
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0" >&2; exit 1; }
pkill -f 'xnu-vt --serve ' 2>/dev/null || true	# it holds pages of the hosted system's
pkill -f "$H/balloon.sh" 2>/dev/null || true	# before xnu.ko goes: it writes xnu.ko's balloon_mb
if [ -d /sys/module/xnu ]; then
  # typed into the hosted console; a hosted kernel that no longer reads would keep the write waiting: 5 s
  printf 'sync\n' | timeout 5 tee -a /dev/xnu-chan0 > /dev/null 2>&1 && sleep 3
  echo 1 > /sys/module/xnu/parameters/stop_run
  for _ in $(seq 1 600); do pgrep -f "insmod .*/xnu.ko" > /dev/null || break; sleep 0.2; done
  rmmod xnu || { echo "xnu.ko is still loaded" >&2; exit 1; }
fi
pkill -x xnudrmd 2>/dev/null || true; sleep 1
# (a program that still shows a frame of the hosted system's, view.sh's say, has that memory from fki.ko: Linux has it back
# when the program ends. Until then fki.ko cannot go, and the next start takes it as it is)
if [ -d /sys/module/fki ] && ! rmmod fki; then echo "fki.ko stays loaded: a program still has a part of the hosted system's memory (an open view of its screen?)"; fi
if [ -e "$H/run/firmware-path.was" ]; then
  tr -d '\n' < "$H/run/firmware-path.was" > /sys/module/firmware_class/parameters/path && rm -f "$H/run/firmware-path.was"
fi
echo "hosted system stopped"
