#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# The hosted macOS's screen, keyboard and pointer in a full-screen window at the panel's resolution
# (tools/hosted/xnu-view.py; --window: not full screen; --mode 1280x800: another resolution), on the run run.sh started,
# which has xnu-vt --serve give it the frames. No root. The hosted desktops are one row with this desktop's workspaces
# where the hosted system runs xnu-spaces (docs/display.md); a run.sh that did not give the user the channel leaves them out.
H=$(cd "$(dirname "$0")" && pwd)	# the run's directory, where this script is linked (README.md, "The run's directory")
R=$(cd "$(dirname "$(readlink -f "$0")")/../../.." && pwd)	# this checkout
if [ -w /dev/xnu-chan1 ]; then set -- --spaces /dev/xnu-chan1 "$@"; else echo "view.sh: no swipe between the two systems' desktops: /dev/xnu-chan1 is not yours" >&2; fi
exec python3 "$R/tools/hosted/xnu-view.py" --frames "$H/run/frames" --input "$H/run/input" --mode native@2 "$@"
