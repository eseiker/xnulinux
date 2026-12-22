#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# .github/workflows/dkms.yml, on a machine that is thrown away, as root: tools/dkms/install.sh with the real dkms and real
# kernel packages. The kernel this distribution would update to is installed after the package, and has to come out with
# both modules by its own installation, with nothing else run.
#   test.sh apt    Ubuntu: the running kernel, then the newest generic kernel's headers
#   test.sh dnf    CentOS with the Hyperscale SIG's Asahi kernels: the two newest kernel-16k. uname is a stand-in there (a
#                  container's running kernel is its host's), which says the older one until the newer is installed
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd); I=$R/tools/dkms/install.sh
has() {	# has KERNEL: both modules, for that kernel, with their licenses, and xnu.ko's symbols from fki.ko
  local m; for m in fki xnu; do
    [ "$(modinfo -k "$1" -F vermagic $m | cut -d' ' -f1)" = "$1" ] || { echo "FAIL  $m.ko of $1"; dkms status; exit 1; }
    [ "$(find "/lib/modules/$1/" -name "$m.ko*" | wc -l)" = 1 ] || { echo "FAIL  more than one $m.ko:"; find "/lib/modules/$1/" -name "$m.ko*"; exit 1; }
  done
  [ "$(modinfo -k "$1" -F license xnu)" = Proprietary ] && [ "$(modinfo -k "$1" -F license fki)" = GPL ] &&
    [ "$(modinfo -k "$1" -F depends xnu)" = fki ] || { echo "FAIL  licenses or dependencies of $1"; exit 1; }
  echo "ok    $1: $(modinfo -k "$1" -n fki) $(modinfo -k "$1" -n xnu)"
}
hasnot() { ! modinfo -k "$1" -n xnu 2>/dev/null || { echo "FAIL  $1 still has xnu.ko"; exit 1; }; echo "ok    $1: none"; }

case $1 in
  apt)
    A=$(uname -r)
    P=$(apt-cache search --names-only '^linux-headers-[0-9.]+-[0-9]+-generic$' | awk '{print $1}' | sort -V | tail -1); B=${P#linux-headers-}
    update() { apt-get install -y -qq "$P" "linux-image-$B"; } ;;
  dnf)
    mapfile -t KS < <(dnf -q --showduplicates --disablerepo='*' --enablerepo=asahi repoquery --qf '%{version}-%{release}.%{arch}\n' kernel-16k-core | sort -V | uniq | tail -2)
    [ ${#KS[@]} = 2 ] || { echo "two kernels are wanted: ${KS[*]}" >&2; exit 1; }
    A=${KS[0]}+16k B=${KS[1]}+16k
    kernel() { dnf install -y -q "kernel-16k-core-$1" "kernel-16k-modules-core-$1" "kernel-16k-devel-$1"; }
    kernel "${KS[0]}"
    mkdir -p /tmp/bin; printf '#!/bin/bash\n[ "$*" != -r ] || { cat /tmp/running; exit; }\nexec /usr/bin/uname "$@"\n' > /tmp/bin/uname
    chmod +x /tmp/bin/uname; echo "$A" > /tmp/running; export PATH=/tmp/bin:$PATH
    update() { kernel "${KS[1]}"; } ;;
  *) echo "usage: $0 apt|dnf" >&2; exit 2 ;;
esac
echo "== the first install, on $A"; bash "$I"; has "$A"; hasnot "$B"
echo "== again: nothing to do"; bash "$I" | tee /tmp/again; grep -q 'are there' /tmp/again
echo "== a kernel update to $B"; update; has "$B"; has "$A"
echo "== a changed source, for both kernels"
before=$(modinfo -k "$A" -F srcversion xnu); echo 'MODULE_INFO(xnulinux_test, "1");' >> "$R/xnu-ko/xnu_main.c"
bash "$I"; has "$A"; has "$B"
[ "$(modinfo -k "$A" -F srcversion xnu)" != "$before" ] && [ "$(modinfo -k "$B" -F xnulinux_test xnu)" = 1 ] || { echo "FAIL  the modules are the earlier source's"; exit 1; }
[ "$(ls -d /usr/src/xnulinux-* | wc -l)" = 1 ] || { echo "FAIL  sources left: $(ls -d /usr/src/xnulinux-*)"; exit 1; }
echo "== a source that does not build: what is installed stays"
before=$(modinfo -k "$A" -F srcversion xnu); echo '#error broken' >> "$R/xnu-ko/xnu_main.c"
! bash "$I" || { echo "FAIL  it said it worked"; exit 1; }
has "$A"; has "$B"; [ "$(modinfo -k "$A" -F srcversion xnu)" = "$before" ]
echo "== remove"; bash "$I" remove; hasnot "$A"; hasnot "$B"
[ -z "$(dkms status xnulinux)$(ls -d /usr/src/xnulinux-* 2>/dev/null || true)" ] || { echo "FAIL  left behind"; exit 1; }
echo "all of it passed"
