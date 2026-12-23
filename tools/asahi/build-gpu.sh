#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# The GPU bridge and xnu-vt, compiled for this system: build-gpu.sh HOST BUILD, as `xnulinux setup` runs it, on the host or, on
# one whose /usr is an image's, in a container of its distribution with both directories at the paths they have outside.
#   HOST    the run's directory (~/xnuvm/host): virgl/prefix, drm/xnudrmd
#   BUILD   where virglrenderer is compiled
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd); H=$1; p=$H/virgl/prefix
if [ ! -e "$p/lib64/libvirglrenderer.so" ]; then PREFIX=$p W=$2/virglrenderer bash "$R/tools/dgx-spark/gpu/build-virglrenderer.sh"; fi
mkdir -p "$H/drm"
export PKG_CONFIG_PATH=$p/lib64/pkgconfig
make -B -C "$R/gpu/xnu-drm" xnudrmd LDLIBS="$(pkg-config --libs virglrenderer) -Wl,-rpath,$p/lib64"
install -m 755 "$R/gpu/xnu-drm/xnudrmd" "$H/drm/xnudrmd"
make -C "$R/tools/hosted/xnu-vt"	# (it stays there, where run.sh takes it for view's frames)
