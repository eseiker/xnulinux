# SPDX-License-Identifier: GPL-2.0-only
# Sourced by run.sh: find_modules DIRECTORY sets FKI_KO and XNU_KO to the two modules to load on the running kernel, both
# from one place: the directory's own fki.ko and xnu.ko (built by hand there) where they are for this kernel, else the
# installed ones. Status 1, with what to do, where neither has them.
# installed NAME KERNEL: the path of the installed one: tools/bootc/install.sh's, or DKMS's (tools/dkms/install.sh).
# load_fki CPUS PARAMETERS: fki.ko, that FKI_KO, loaded with them.
SYSMOD=${SYSMOD:-/sys/module} SYSVM=${SYSVM:-/proc/sys/vm} VARMOD=${VARMOD:-/var/lib/xnulinux/modules}	# (other directories: tests/scripts)
built_for() { [ "$(modinfo -F vermagic "$1" 2>/dev/null | cut -d' ' -f1)" = "$(uname -r)" ]; }
installed() { if [ -e "$VARMOD/$2/$1.ko" ]; then echo "$VARMOD/$2/$1.ko"; else modinfo -k "$2" -n "$1" 2>/dev/null; fi; }
find_modules() {
  local k; k=$(uname -r)
  if [ -e "$1/fki.ko" ] && [ -e "$1/xnu.ko" ]; then
    FKI_KO=$1/fki.ko XNU_KO=$1/xnu.ko
    if built_for "$FKI_KO" && built_for "$XNU_KO"; then echo "modules: $1/{fki,xnu}.ko, built by hand"; return 0; fi
    echo "modules: $1/{fki,xnu}.ko are not built for $k: not used"
  fi
  FKI_KO=$(installed fki "$k") && XNU_KO=$(installed xnu "$k") && built_for "$FKI_KO" && built_for "$XNU_KO" ||
    { echo "no fki.ko and xnu.ko for $k: sudo bash tools/dkms/install.sh builds them, and for every kernel after it (tools/bootc/install.sh where /usr is an image's)" >&2; return 1; }
  echo "modules: $FKI_KO, $XNU_KO"
}

fki_param() { cat "$SYSMOD/fki/parameters/$1" 2>/dev/null || echo 0; }	# (0 too for an fki.ko from before it had that one)

# whether the fki.ko that is loaded (at boot, by boot-once.sh's unit, or for an earlier run) will do for PARAMETERS: it is
# FKI_KO's build, and has the reservation or the carve-out they ask for, or none where they ask for none
fki_will_do() {
  local is=$SYSMOD/fki/srcversion
  [ ! -e "$is" ] || [ "$(cat "$is")" = "$(modinfo -F srcversion "$FKI_KO")" ] || return 1
  case $1 in
    reserve_mb=*) [ "$(fki_param reserved_mb)" != 0 ] ;;
    carve_base=*) [ "$(fki_param carve_mb)" != 0 ] ;;
    *) [ "$(fki_param reserved_mb)" = 0 ] ;;
  esac
}

load_fki() {
  local cpus=$1 params=$2 try
  if [ -d "$SYSMOD/fki" ]; then
    pkill -x xnudrmd 2>/dev/null || true	# an earlier run's: it has fki's device open
    for _ in $(seq 1 50); do pgrep -x xnudrmd > /dev/null || break; sleep 0.1; done
    if fki_will_do "$params"; then echo "$cpus" > "$SYSMOD/fki/parameters/cpu_list"; return; fi
    rmmod fki || return 1
  fi
  for try in 1 2 3 4 5; do
    # the area holds Linux's movable pages until fki.ko takes it: the page cache out first, and again when a page in it
    # could not be moved at that moment
    case $params in reserve_mb=*) sync; echo 3 > "$SYSVM/drop_caches"; echo 1 > "$SYSVM/compact_memory" ;; esac
    insmod "$FKI_KO" cpu_list="$cpus" $params || return 1
    case $params in reserve_mb=*) [ "$(fki_param reserved_mb)" = 0 ] || return 0 ;; *) return 0 ;; esac
    rmmod fki; echo "try $try: fki.ko did not get its ${params#reserve_mb=} MiB from the area ($(grep CmaFree /proc/meminfo | tr -s ' '))"
    [ $try = 5 ] || sleep 3
  done
  echo "pages in the area that cannot be moved: sooner after the boot, or a smaller RESERVE_MB" >&2; return 1
}
