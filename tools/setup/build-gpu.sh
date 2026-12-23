#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# The GPU bridge and xnu-vt, compiled for this system: build-gpu.sh HOST BUILD, as `xnulinux setup` runs it, on the host or, on
# one whose /usr is an image's, in a container of its distribution with both directories at the paths they have outside.
#   HOST    the run's directory (~/xnuvm/host): virgl/prefix, drm/xnudrmd
#   BUILD   where virglrenderer is compiled
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd); H=$1; p=$H/virgl/prefix
lib() { [ ! -d "$p" ] || dirname "$(find "$p" -name libvirglrenderer.so)"; }	# (lib64, or lib/aarch64-linux-gnu)
if [ ! -e "$(lib)/libvirglrenderer.so" ]; then PREFIX=$p W=$2/virglrenderer bash "$R/tools/dgx-spark/gpu/build-virglrenderer.sh"; fi
mkdir -p "$H/drm"
l=$(lib); export PKG_CONFIG_PATH=$l/pkgconfig
make -B -C "$R/gpu/xnu-drm" xnudrmd LDLIBS="$(pkg-config --libs virglrenderer) -Wl,-rpath,$l"
install -m 755 "$R/gpu/xnu-drm/xnudrmd" "$H/drm/xnudrmd"
make -C "$R/tools/hosted/xnu-vt"	# (it stays there, where run.sh takes it for view's frames)
