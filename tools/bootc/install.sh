#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# On a Linux whose /usr is an image's (bootc, on composefs or ostree), as root: fki.ko and xnu.ko where the machine keeps
# files of its own, /var/lib/xnulinux, since DKMS's place is in /usr. Built for the running kernel, and when an update of
# the image brings another, for that one at its first boot, by a systemd unit (xnulinux-modules.service).
#   install.sh          this checkout's modules. Again after `git pull`: a changed source replaces the one before it, the
#                       same one is left alone
#   install.sh build    the unit's, from there: the modules of the source in /var/lib/xnulinux, for the running kernel
#   install.sh remove   all of it
# The compiler and the kernel's headers are the image's where it has them, else a container's (tools/setup/distro.sh; the
# headers are the package of the distribution that has them). KDIR: the headers' directory, for a kernel no repository has any more.
# BUILD_IMAGE: another container image than the distribution's own, for the kernels after this one too.
# xnu.ko is built on the machine that loads it and not handed on (docs/hosted-service.md), so it is not to go into an image.
set -euo pipefail
D=$(cd "$(dirname "$0")" && pwd)
VAR=${VAR:-/var/lib/xnulinux} MODULES=${MODULES:-/lib/modules} UNITS=${UNITS:-/etc/systemd/system}	# (other directories: tests/scripts)
UNIT=xnulinux-modules.service
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0 $*" >&2; exit 1; }
K=$(uname -r)

build() {	# from $VAR/src, whose version is $VAR/src/version
  local V kdir=${KDIR:-$MODULES/$K/build} out=$VAR/modules/$K m
  V=$(cat "$VAR/src/version")
  if [ "$(cat "$out/version" 2>/dev/null)" = "$V" ]; then echo "$K: fki.ko and xnu.ko are there ($V)"; return; fi
  [ -z "${KDIR:-}" ] || [ -e "$KDIR/Makefile" ] || { echo "KDIR=$KDIR: no kernel headers there" >&2; return 1; }
  echo "$K: building fki.ko and xnu.ko"
  # (W is not local: the trap runs after this function)
  W=$(mktemp -d "$VAR/build.XXXXXX"); trap 'rm -rf "${W:?}"' EXIT; cp -R "$VAR/src/." "$W/"
  if [ -e "$kdir/Makefile" ]; then
    kdir=$(readlink -f "$kdir")
    if command -v gcc > /dev/null && command -v make > /dev/null; then make -s -C "$kdir" M="$W" modules
    else in_container -v "$W:$W" -v "$kdir:$kdir:ro" -- modules "" "make -s -C '$kdir' M='$W' modules"; fi
  else
    build_image > /dev/null || return 1
    # (the modules' directory with its link to them comes with the headers on some distributions, on others with the kernel)
    in_container -v "$W:$W" -- modules "$K" "for k in /usr/src/kernels/$K /usr/src/linux-headers-$K /lib/modules/$K/build; do
        [ ! -e \$k/Makefile ] || exec make -s -C \$k M='$W' modules; done; echo 'no headers of $K' >&2; exit 1" ||
      { echo "not built. Where it is the headers ($(headers "$(family)" "$K" | head -1)) that no repository has: unpack that package, and KDIR= their directory in it" >&2; return 1; }
  fi
  rm -rf "${out:?}.new"; mkdir -p "$out.new"
  for m in fki xnu; do
    [ "$(modinfo -F vermagic "$W/$m-ko/$m.ko" | cut -d' ' -f1)" = "$K" ] || { echo "$m.ko did not come out for $K" >&2; return 1; }
    install -m 644 "$W/$m-ko/$m.ko" "$out.new/$m.ko"
  done
  echo "$V" > "$out.new/version"
  # a systemd unit may load a module of this type, and not one of /var/lib's
  if command -v selinuxenabled > /dev/null && selinuxenabled; then chcon -R -t modules_object_t "$out.new"; fi
  rm -rf "${out:?}"; mv "$out.new" "$out"
  echo "$K: $out ($V)"
}

case ${1:-} in
  "")
    . "$D/../dkms/source.sh"; . "$D/../setup/distro.sh"
    mkdir -p "$VAR"; S=$(mktemp -d "$VAR/src.XXXXXX"); trap 'rm -rf "${S:?}"' EXIT
    module_source "$D/../.." "$S"; echo "$V" > "$S/version"; chmod -R u=rwX,go=rX "$S"
    if [ "$(cat "$VAR/src/version" 2>/dev/null)" != "$V" ]; then
      rm -rf "${VAR:?}/src.before"; [ ! -d "$VAR/src" ] || mv "$VAR/src" "$VAR/src.before"; mv "$S" "$VAR/src"
    fi
    # (in a shell of its own, which an error ends, as it does not in a function on the left of ||)
    s=0; ( build ) & wait $! || s=$?
    if [ $s != 0 ]; then
      if [ -d "$VAR/src.before" ]; then rm -rf "${VAR:?}/src"; mv "$VAR/src.before" "$VAR/src"; fi
      echo "the modules do not build for the running kernel $K (what was there before stays)" >&2; exit 1
    fi
    rm -rf "${VAR:?}/src.before"
    # another kernel's of the source before: built again when that kernel boots
    for d in "$VAR"/modules/*/; do [ "$(cat "$d/version" 2>/dev/null)" = "$V" ] || rm -rf "${d:?}"; done
    install -m 755 "$D/install.sh" "$VAR/install.sh"; install -m 644 "$D/../setup/distro.sh" "$VAR/distro.sh"
    cat > "$UNITS/$UNIT" <<EOF
[Unit]
Description=xnulinux: fki.ko and xnu.ko for a kernel that has none yet
ConditionPathExists=!$VAR/modules/%v/version
Wants=network-online.target
After=network-online.target docker.service

[Service]
Type=oneshot
${BUILD_IMAGE:+Environment=BUILD_IMAGE=$BUILD_IMAGE}
ExecStart=/bin/bash $VAR/install.sh build
TimeoutStartSec=30min

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable -q "$UNIT" ;;
  build) . "$D/distro.sh"; build ;;
  remove)
    if [ -e "$UNITS/$UNIT" ]; then systemctl disable -q "$UNIT"; rm -f "${UNITS:?}/${UNIT:?}"; systemctl daemon-reload; fi
    rm -rf "${VAR:?}/src" "${VAR:?}/modules" "${VAR:?}/install.sh" "${VAR:?}/distro.sh"; echo "removed: fki.ko, xnu.ko and their source in $VAR" ;;
  *) echo "usage: $0 [build|remove]" >&2; exit 2 ;;
esac
