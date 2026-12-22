#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In macOS, with no checkout: fetch this repository's sources into ~/xnulinux-mac/src and run prepare.sh of them.
#   curl -fsSL https://raw.githubusercontent.com/eseiker/xnulinux/asahi/easy-setup/tools/asahi/mac/get.sh | bash -s -- --out /Volumes/DRIVE/xnulinux
# The arguments are prepare.sh's. REPO and REF: another repository, branch or commit.
set -euo pipefail
main() {	# (a function: nothing runs of a download that was cut short)
  local repo=${REPO:-eseiker/xnulinux} ref=${REF:-asahi/easy-setup} src=$HOME/xnulinux-mac/src
  mkdir -p "$src"
  curl -fsSL "https://github.com/$repo/archive/$ref.tar.gz" | tar -C "$src" --strip-components=1 -xzf -
  exec bash "$src/tools/asahi/mac/prepare.sh" "$@" < /dev/tty	# (its question: this script's own input is the download)
}
main "$@"
