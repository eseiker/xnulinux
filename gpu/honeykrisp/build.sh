#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Asahi host, in a Fedora toolbox (the host's /usr stays as it is): build Mesa's Vulkan driver for Apple's GPUs
# (Honeykrisp) with our patches (patches/), into a prefix of its own that only xnudrmd is pointed at (run.sh: VK_DRIVER_FILES
# when $PREFIX/share/vulkan/icd.d/asahi_icd.*.json is there). Then list the device through that ICD.
#   PREFIX (~/xnuvm/host/mesa): where it is installed; the ICD names the library by this path, so build it in place
#   W (~/w/honeykrisp): the work directory
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MESA=26.3.1
PREFIX=${PREFIX:-$HOME/xnuvm/host/mesa}
W=${W:-$HOME/w/honeykrisp}; mkdir -p "$W"; cd "$W"; W=$PWD
# Honeykrisp's shader library (libagx) is compiled from OpenCL C at build time: clang, LLVM, libclc and the SPIR-V
# translator besides Mesa's usual build tools. Libraries by what they provide (pkgconfig(...)): their packages change
# names between releases (libclc-devel is a subpackage of llvm from Fedora 45 on)
sudo dnf install -y -q meson ninja-build gcc gcc-c++ python3-mako python3-pyyaml python3-packaging bison flex \
  glslang llvm-devel clang-devel 'pkgconfig(libclc)' 'pkgconfig(LLVMSPIRVLib)' 'pkgconfig(SPIRV-Tools)' \
  'pkgconfig(libdrm)' 'pkgconfig(expat)' 'pkgconfig(zlib)' 'pkgconfig(libzstd)' 'pkgconfig(libudev)' \
  'pkgconfig(vulkan)' vulkan-tools > /dev/null
# (under another name until it is whole: an error page or a transfer cut short is not the tarball of the next run)
[ -f mesa-$MESA.tar.xz ] || { curl -fsSLo mesa-$MESA.tar.xz.part https://archive.mesa3d.org/mesa-$MESA.tar.xz; mv mesa-$MESA.tar.xz.part mesa-$MESA.tar.xz; }
rm -rf mesa && mkdir mesa && tar -C mesa --strip-components=1 -xf mesa-$MESA.tar.xz
for p in "$HERE"/patches/*.patch; do patch -d mesa -p1 --no-backup-if-mismatch -s < "$p"; done
meson setup mesa/build mesa --prefix="$PREFIX" --buildtype=release -Dvulkan-drivers=asahi -Dgallium-drivers= \
  -Dplatforms= -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled \
  -Dvideo-codecs= -Dllvm=enabled > setup.log 2>&1 || { tail -30 setup.log; exit 1; }
ninja -C mesa/build install > ninja.log 2>&1 || { grep -E "error|FAILED" ninja.log | head -30; exit 1; }
ICD=$(ls "$PREFIX"/share/vulkan/icd.d/asahi_icd.*.json)
VK_DRIVER_FILES="$ICD" vulkaninfo 2>/dev/null | grep -E "deviceName|driverInfo|rasterizationOrderColorAttachmentAccess" | sort -u
# The patch's check (test/ordered-read.c): a rasterization-ordered input attachment read compiles to a read of the tile,
# a plain one to a texture fetch, for the formats macOS's surfaces take (RGBA8, BGRA8, RGBA16F)
glslangValidator -V "$HERE"/test/fullscreen.vert -o fullscreen.spv > /dev/null
glslangValidator -V "$HERE"/test/ordered-read.frag -o ordered-read.spv > /dev/null
cc -O2 "$HERE"/test/ordered-read.c -o ordered-read -lvulkan
for fmt in 37 44 97; do
  VK_DRIVER_FILES="$ICD" FMT=$fmt AGX_MESA_DEBUG=shaders ./ordered-read ordered > ordered.log 2>&1 &&
    grep -q ld_tile ordered.log || { echo "format $fmt: the ordered read is not a read of the tile (ordered.log)" >&2; exit 1; }
done
VK_DRIVER_FILES="$ICD" AGX_MESA_DEBUG=shaders ./ordered-read plain > plain.log 2>&1 && ! grep -q ld_tile plain.log ||
  { echo "the plain read reads the tile, or failed (plain.log)" >&2; exit 1; }
echo "installed: $ICD (ordered input attachment reads from the tile: checked)"
