# SPDX-License-Identifier: GPL-2.0-only
# Sourced by install.sh and tools/bootc/install.sh: module_source CHECKOUT DIRECTORY puts the package's source there, the two
# modules' own files and the one header they take from xnu-patches/. V, its version, is its contents' hash: a checkout is
# not a release, and one with changes of its own gets a version too.
module_source() {
  local R=$1 S=$2
  mkdir -p "$S/fki-ko" "$S/xnu-ko" "$S/xnu-patches/include" "$S/LICENSES"
  cp "$R"/fki-ko/{Makefile,*.c,*.h} "$S/fki-ko/"
  cp "$R"/xnu-ko/{Makefile,*.c,*.h,*.S} "$S/xnu-ko/"
  cp "$R/xnu-patches/include/linux64_abi.h" "$S/xnu-patches/include/"
  cp "$R"/LICENSES/{GPL-2.0-only,APSL-2.0}.txt "$S/LICENSES/"
  cp "$R/tools/dkms/Kbuild" "$R/tools/dkms/dkms.conf" "$S/"
  V=0.$(cd "$S" && find . -type f | LC_ALL=C sort | xargs sha256sum | sha256sum | cut -c1-12)
}
