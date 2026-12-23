# SPDX-License-Identifier: GPL-2.0-only
# Sourced: what differs between the Linux distributions the hosted system is set up on.
#   family                       this Linux's package manager, by its os-release: dnf, apt, pacman, zypper; nothing for another
#   names FAMILY SET             the packages of a SET there: modules (what compiles fki.ko and xnu.ko), gpu (the GPU bridge
#                                and xnu-vt), view (tools/hosted/xnu-view.py)
#   headers FAMILY KERNEL        the package with the kernel's headers, and the one that brings the next kernel's
#   need FAMILY PACKAGE...       those that are not here installed
#   mac                          whether this is a Mac (under Asahi)
#   image_host                   whether /usr is an image's (bootc, on composefs or ostree), which takes no packages
#   one_shot_loader              whether the boot loader takes an entry for one boot as systemd-boot does
#   in_container [OPTION...] -- SETS KERNEL COMMAND
#                                COMMAND (bash) in a container of this Linux's own distribution and release, thrown away
#                                after it, with the packages of SETS and KERNEL's headers (or "") installed there from the
#                                distribution's repositories and this Linux's. OPTIONs are podman's or docker's: podman is
#                                taken where it is there, else docker. What COMMAND makes is the caller's own either way.
#                                BUILD_IMAGE: another image than the one its os-release says
CMDLINE=${CMDLINE:-/proc/cmdline} OSTREE=${OSTREE:-/run/ostree-booted} HOST_ETC=${HOST_ETC:-/etc} EFIVARS=${EFIVARS:-/sys/firmware/efi/efivars} DT=${DT:-/proc/device-tree}	# (others: tests, CI)
DISTRO_SH=$(readlink -f "${BASH_SOURCE[0]}")
mac() { grep -qsa apple, "$DT/compatible"; }
image_host() { [ -e "$OSTREE" ] || grep -qE '(^| )composefs(\.digest)?=' "$CMDLINE"; }
one_shot_loader() {	# (LoaderFeatures, after four bytes of the variable's attributes: bit 3)
  local f; f=$(ls "$EFIVARS"/LoaderFeatures-* 2>/dev/null) && [ $(( $(od -An -tu1 -j4 -N1 "$f") & 8 )) != 0 ]
}

grub_editenv() { if type -P grub2-editenv > /dev/null; then grub2-editenv "$@"; else grub-editenv "$@"; fi; }	# (Debian's and Arch's name)

family() {
  (
    . "$HOST_ETC/os-release"
    case " $ID ${ID_LIKE:-} " in
      *" fedora"*|*" centos "*|*" rhel "*) echo dnf ;;
      *" debian "*|*" ubuntu "*) echo apt ;;
      *" arch"*) echo pacman ;;
      *suse*) echo zypper ;;
    esac
  )
}

names() {
  case $1:$2 in
    # (elfutils-libs, libelf1: what the headers' own programs are linked with. apt's and pacman's headers bring theirs)
    dnf:modules) echo gcc make diffutils findutils elfutils-libs ;;
    zypper:modules) echo gcc make diffutils findutils libelf1 ;;
    apt:modules|pacman:modules) echo gcc make ;;
    dnf:gpu) echo gcc gcc-c++ make patch tar python3 python3-mako python3-pyyaml meson ninja-build pkgconf-pkg-config \
      libdrm-devel libepoxy-devel vulkan-headers vulkan-loader-devel ;;
    apt:gpu) echo gcc g++ make patch tar curl python3 python3-mako python3-yaml meson ninja-build pkg-config \
      libdrm-dev libepoxy-dev libvulkan-dev libgbm-dev libegl-dev ;;
    pacman:gpu) echo gcc make patch tar curl python python-mako python-yaml meson ninja pkgconf \
      libdrm libepoxy vulkan-headers vulkan-icd-loader mesa ;;
    zypper:gpu) echo gcc gcc-c++ make patch tar curl python3 python3-Mako python3-PyYAML meson ninja pkgconf-pkg-config \
      libdrm-devel libepoxy-devel vulkan-headers vulkan-devel libgbm-devel ;;
    dnf:view) echo python3-gobject gtk4 ;;
    apt:view) echo python3-gi gir1.2-gtk-4.0 ;;
    pacman:view) echo python-gobject gtk4 ;;
    zypper:view) echo python3-gobject python3-gobject-Gdk typelib-1_0-Gtk-4_0 ;;
  esac
}

headers() {
  local k=$2
  case $1 in
    # kernel-16k-devel-VERSION for VERSION+16k, else kernel-devel-VERSION: once one is here, updates bring the next one
    dnf) case $k in *+*) echo "kernel-${k##*+}-devel-${k%+*}" ;; *) echo "kernel-devel-$k" ;; esac ;;
    # and linux-headers-generic (-azure, -arm64...) beside the linux-image-generic that brings the kernels
    apt) echo "linux-headers-$k"
      { dpkg-query -W -f '${Package} ${Depends}\n' 'linux-image-*' 2>/dev/null || true; } |
        awk -v k="$k" 'index($1, k) == 0 && index($0, "linux-image-" k) { sub("linux-image", "linux-headers", $1); print $1 }' ;;
    pacman) echo "$(pacman -Qqo "/usr/lib/modules/$k/modules.builtin")-headers" ;;
    zypper) echo "kernel-${k##*-}-devel" ;;
  esac
}

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }
need() {
  local f=$1 p want=(); shift
  for p; do
    case $f in
      dnf|zypper) rpm -q --whatprovides "$p" > /dev/null 2>&1 ;;
      apt) [ "$(dpkg-query -W -f '${db:Status-Status}' "$p" 2>/dev/null)" = installed ] ;;
      pacman) pacman -T "$p" > /dev/null ;;
    esac || want+=("$p")
  done
  [ ${#want[@]} != 0 ] || return 0
  case $f in
    dnf) as_root dnf install -y "${want[@]}" ;;
    # (a repository that does not answer is no loss where the packages are in another)
    apt) as_root apt-get update -qq || true; as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${want[@]}" ;;
    pacman) as_root pacman -S --needed --noconfirm "${want[@]}" ;;
    zypper) as_root zypper --non-interactive install "${want[@]}" ;;
  esac
}

build_image() {
  if [ -n "${BUILD_IMAGE:-}" ]; then echo "$BUILD_IMAGE"; return; fi
  (
    . "$HOST_ETC/os-release"
    case $ID in
      centos) echo "quay.io/centos/centos:stream${VERSION_ID%%.*}" ;;
      fedora|fedora-asahi-remix) echo "quay.io/fedora/fedora:$VERSION_ID" ;;
      # (a release's version is 10.1, Kitten's is 10)
      almalinux) case $VERSION_ID in *.*) echo "docker.io/library/almalinux:${VERSION_ID%%.*}" ;; *) echo "docker.io/library/almalinux:$VERSION_ID-kitten" ;; esac ;;
      debian|ubuntu) echo "docker.io/library/$ID:${VERSION_ID:-$VERSION_CODENAME}" ;;
      opensuse-tumbleweed) echo registry.opensuse.org/opensuse/tumbleweed:latest ;;
      *) echo "no container image is known for $ID ${VERSION_ID:-}: BUILD_IMAGE= one of the same distribution" >&2; exit 1 ;;
    esac
  )
}

container_engine() {	# ENGINE: its command. OWNER: whom the container's root has to become for its files to be the caller's
  ENGINE=(podman) OWNER=
  ! command -v podman > /dev/null || return 0
  command -v docker > /dev/null || { echo "neither podman nor docker, one of which compiles beside an image without compilers" >&2; return 1; }
  ENGINE=(docker)
  [ "$(id -u)" != 0 ] || return 0
  docker info > /dev/null 2>&1 || ENGINE=(sudo docker)	# (a user outside the docker group)
  # docker's containers are its daemon's: their root is the machine's, not the caller as it is with podman
  case $("${ENGINE[@]}" info -f '{{.SecurityOptions}}') in *rootless*) ;; *) OWNER=$(id -u):$(id -g) ;; esac
}

repositories() {	# in the container: this Linux's repositories beside the container's own, whose files stay
  local d
  case $(. /etc/os-release; echo "$1:$ID") in
    dnf:fedora*) ;;
    dnf:*) dnf install -y -q epel-release dnf-plugins-core; dnf config-manager --set-enabled crb ;;
  esac
  for d in $REPOSITORIES; do
    if [ -d "/host-etc/$d" ]; then mkdir -p "/etc/$d"; cp -Rn "/host-etc/$d/." "/etc/$d/"; fi
  done
  case $1 in
    dnf) echo skip_if_unavailable=1 >> /etc/dnf/dnf.conf ;;
    zypper) zypper --non-interactive --gpg-auto-import-keys refresh ;;
    pacman) pacman -Sy --noconfirm ;;
  esac
}
REPOSITORIES="yum.repos.d pki/rpm-gpg dnf/vars apt/sources.list.d apt/keyrings apt/trusted.gpg.d apt/preferences.d zypp/repos.d"

in_container() {
  local image options=() d
  while [ "$1" != -- ]; do options+=("$1"); shift; done
  container_engine && image=$(build_image) || return 1
  # the kernel's headers may be in no repository but this Linux's
  for d in $REPOSITORIES; do [ ! -d "$HOST_ETC/$d" ] || options+=(-v "$HOST_ETC/$d:/host-etc/$d:ro"); done
  "${ENGINE[@]}" run --rm --security-opt label=disable -v "$DISTRO_SH:/distro.sh:ro" "${options[@]}" "$image" bash -euo pipefail -c '
    . /distro.sh; f=$(family); repositories "$f"
    p=$(for s in $1; do names "$f" "$s"; done; [ -z "$2" ] || headers "$f" "$2")
    need "$f" $p
    if [ -z "$4" ]; then bash -euo pipefail -c "$3"
    else chroot --userspec="$4" / env HOME=/tmp bash -euo pipefail -c "$3"; fi' bash "$2" "$3" "$4" "$OWNER"
}
