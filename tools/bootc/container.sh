# SPDX-License-Identifier: GPL-2.0-only
# Sourced: a compiler for a Linux whose /usr is an image's (bootc, on composefs or ostree), which takes no packages.
#   image_host                   whether this Linux is one
#   one_shot_loader              whether its boot loader takes an entry for one boot as systemd-boot does
#   in_container [PODMAN OPTION...] -- PACKAGES COMMAND
#                                COMMAND (bash) in a container of this Linux's own distribution and release, thrown away
#                                after it, with PACKAGES (a list in one word) installed there from the distribution's
#                                repositories and this Linux's. BUILD_IMAGE: another image than the one its os-release says
CMDLINE=${CMDLINE:-/proc/cmdline} OSTREE=${OSTREE:-/run/ostree-booted} HOST_ETC=${HOST_ETC:-/etc} EFIVARS=${EFIVARS:-/sys/firmware/efi/efivars}	# (others: tests, CI)
image_host() { [ -e "$OSTREE" ] || grep -qE '(^| )composefs(\.digest)?=' "$CMDLINE"; }
one_shot_loader() {	# (LoaderFeatures, after four bytes of the variable's attributes: bit 3)
  local f; f=$(ls "$EFIVARS"/LoaderFeatures-* 2>/dev/null) && [ $(( $(od -An -tu1 -j4 -N1 "$f") & 8 )) != 0 ]
}

build_image() {
  if [ -n "${BUILD_IMAGE:-}" ]; then echo "$BUILD_IMAGE"; return; fi
  (
    . "$HOST_ETC/os-release"
    case $ID in
      centos) echo "quay.io/centos/centos:stream${VERSION_ID%%.*}" ;;
      fedora|fedora-asahi-remix) echo "quay.io/fedora/fedora:$VERSION_ID" ;;
      *) echo "no container image is known for $ID $VERSION_ID: BUILD_IMAGE= one of the same distribution" >&2; exit 1 ;;
    esac
  )
}

in_container() {
  local image options=() d
  while [ "$1" != -- ]; do options+=("$1"); shift; done
  command -v podman > /dev/null || { echo "no podman, which compiles beside an image without compilers" >&2; return 1; }
  image=$(build_image) || return 1
  # this Linux's repositories beside the container's own, whose files stay: the kernel's may be in no other
  for d in yum.repos.d pki/rpm-gpg dnf/vars; do [ ! -d "$HOST_ETC/$d" ] || options+=(-v "$HOST_ETC/$d:/host-etc/$d:ro"); done
  podman run --rm --security-opt label=disable "${options[@]}" "$image" bash -euo pipefail -c '
    if grep -q "^ID=.*centos" /etc/os-release; then
      dnf install -y -q epel-release dnf-plugins-core; dnf config-manager --set-enabled crb
    fi
    for d in yum.repos.d pki/rpm-gpg dnf/vars; do
      if [ -d "/host-etc/$d" ]; then mkdir -p "/etc/$d"; cp -Rn "/host-etc/$d/." "/etc/$d/"; fi
    done
    dnf install -y -q --setopt="*.skip_if_unavailable=1" $1
    eval "$2"' bash "$2" "$3"
}
