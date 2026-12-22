#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On the Linux host, as root: fki.ko and xnu.ko as a DKMS package, so that every kernel this Linux gets has both, built on
# this machine when the kernel is installed (or, where its headers came later, at the first boot of it):
#   install.sh          this checkout's modules, for every installed kernel whose headers are there. Again after
#                       `git pull`: a changed source replaces the one before it, the same one is left alone
#   install.sh remove   both modules and their source, from every kernel
# What is put in /usr/src is source alone, and what is built stays on this machine: xnu.ko is no module to hand on
# (LICENSE, docs/hosted-service.md §2.1), so no `dkms mkbmdeb` or `mktarball` of it either. Neither module is loaded here,
# nor at boot by this (on a Mac, tools/asahi/host/boot-once.sh has fki.ko loaded in the boots it sets up).
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd); NAME=xnulinux
MODULES=${MODULES:-/lib/modules}; SRC=${SRC:-/usr/src}	# (other directories: tests/scripts)
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0 $*" >&2; exit 1; }
command -v dkms > /dev/null || { echo "no dkms: install it (Fedora: dnf install dkms; CentOS, RHEL: the same, from EPEL; Ubuntu: apt install dkms)" >&2; exit 1; }

versions() { dkms status "$NAME" | sed -nE "s|^$NAME/([^,: ]+).*|\1|p" | sort -u; }
drop() { dkms remove "$NAME/$1" --all > /dev/null; rm -rf "${SRC:?}/$NAME-$1"; }

case ${1:-} in
  "") ;;
  remove) for v in $(versions); do drop "$v"; echo "removed $NAME/$v"; done; exit 0 ;;
  *) echo "usage: $0 [remove]" >&2; exit 2 ;;
esac

K=$(uname -r)
[ -e "$MODULES/$K/build/Makefile" ] || {
  echo "no headers of the running kernel ($MODULES/$K/build). Fedora, CentOS: dnf install its kernel-devel package (kernel-16k-devel-${K%+16k} for a +16k one); Ubuntu: apt install linux-headers-$K" >&2; exit 1; }

# the package's source: the two modules' own files and the one header they take from xnu-patches/. Its version is its
# contents' hash: a checkout is not a release, and one with changes of its own gets a version too
S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
mkdir -p "$S/fki-ko" "$S/xnu-ko" "$S/xnu-patches/include" "$S/LICENSES"
cp "$R"/fki-ko/{Makefile,*.c,*.h} "$S/fki-ko/"
cp "$R"/xnu-ko/{Makefile,*.c,*.h,*.S} "$S/xnu-ko/"
cp "$R/xnu-patches/include/linux64_abi.h" "$S/xnu-patches/include/"
cp "$R"/LICENSES/{GPL-2.0-only,APSL-2.0}.txt "$S/LICENSES/"
cp "$R/tools/dkms/Kbuild" "$R/tools/dkms/dkms.conf" "$S/"
V=0.$(cd "$S" && find . -type f | LC_ALL=C sort | xargs sha256sum | sha256sum | cut -c1-12)
sed -i "s/@VERSION@/$V/" "$S/dkms.conf"
OLD=$(versions | grep -vxF "$V" || true)
if ! versions | grep -qxF "$V"; then
  rm -rf "${SRC:?}/$NAME-$V"; cp -r "$S" "$SRC/$NAME-$V"; chmod -R u=rwX,go=rX "$SRC/$NAME-$V"
  dkms add "$NAME/$V" > /dev/null
fi

# the running kernel first: where it does not build there, nothing that was there before is touched
others=$(for d in "$MODULES"/*/build; do k=$(basename "$(dirname "$d")"); [ "$k" = "$K" ] || [ ! -e "$d/Makefile" ] || echo "$k"; done)
for k in $K $others; do
  if dkms status "$NAME/$V" -k "$k" | grep -q ': installed'; then echo "$k: fki.ko and xnu.ko are there ($V)"; continue; fi
  echo "$k: building fki.ko and xnu.ko"
  # the one before it is taken out once this one is built: DKMS would leave its fki.ko beside a new fki.ko.zst (a kernel's
  # headers can come before its modules, whose compression DKMS follows), and depmod may pick either
  if dkms build "$NAME/$V" -k "$k" > "$S/log" 2>&1 && { for v in $OLD; do
      ! dkms status "$NAME/$v" -k "$k" | grep -q ': installed' || dkms uninstall "$NAME/$v" -k "$k" >> "$S/log" 2>&1; done; } &&
     dkms install "$NAME/$V" -k "$k" --force >> "$S/log" 2>&1; then
    echo "$k: installed ($V)"; continue
  fi
  tail -5 "$S/log" >&2
  log=$(ls -t /var/lib/dkms/$NAME/"$V"/build/make.log /var/lib/dkms/$NAME/"$V"/*/*/log/make.log 2>/dev/null | head -1 || true)
  [ -z "$log" ] || grep -E 'error|Error' "$log" | head -20 >&2 || true
  if [ "$k" = "$K" ]; then
    [ -z "$log" ] || cp "$log" "/var/log/$NAME-dkms.log"
    drop "$V"; echo "the modules do not build for the running kernel $k (${log:+/var/log/$NAME-dkms.log; }what was installed before stays)" >&2; exit 1
  fi
  echo "$k: they do not build for this kernel: xnulinux does not run on it" >&2; BAD=1
done
for v in $OLD; do drop "$v"; echo "removed the source before it ($v)"; done
# DKMS's own unit builds at boot what a kernel's installation could not (its headers installed after it)
[ ! -e /usr/lib/systemd/system/dkms.service ] || systemctl enable -q dkms.service
[ -z "${BAD:-}" ] || exit 1
