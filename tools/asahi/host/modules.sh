# SPDX-License-Identifier: GPL-2.0-only
# Sourced by run.sh: find_modules DIRECTORY sets FKI_KO and XNU_KO to the two modules to load on the running kernel, both
# from one place: the directory's own fki.ko and xnu.ko (built by hand there) where they are for this kernel, else those
# DKMS built for it (tools/dkms/install.sh). Status 1, with what to do, where neither has them.
built_for() { [ "$(modinfo -F vermagic "$1" 2>/dev/null | cut -d' ' -f1)" = "$(uname -r)" ]; }
find_modules() {
  local k; k=$(uname -r)
  if [ -e "$1/fki.ko" ] && [ -e "$1/xnu.ko" ]; then
    FKI_KO=$1/fki.ko XNU_KO=$1/xnu.ko
    if built_for "$FKI_KO" && built_for "$XNU_KO"; then echo "modules: $1/{fki,xnu}.ko, built by hand"; return 0; fi
    echo "modules: $1/{fki,xnu}.ko are not built for $k: not used"
  fi
  FKI_KO=$(modinfo -n fki 2>/dev/null) && XNU_KO=$(modinfo -n xnu 2>/dev/null) && built_for "$FKI_KO" && built_for "$XNU_KO" ||
    { echo "no fki.ko and xnu.ko for $k: sudo bash tools/dkms/install.sh builds them (and for every kernel after it)" >&2; return 1; }
  echo "modules: $FKI_KO, $XNU_KO"
}
