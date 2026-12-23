#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Arguments for the kernel with a GRUB whose menu is generated from /etc/default/grub (Debian, Ubuntu, Arch, openSUSE), as
# root. Boot loader entry files, GRUB's too, are boot-once.sh's and entries.sh's.
#   grub.sh once ARGS     one more menu entry, the booted one with ARGS, for the next boot only. It is in GRUB's own place for
#                         entries by hand, custom.cfg, which the generated menu reads: the menu itself is not written again
#   grub.sh always ARGS   ARGS on every kernel, the ones installed later too (/etc/default/grub)
#   grub.sh remove        both taken away
set -euo pipefail
. "$(dirname "$(readlink -f "$0")")/distro.sh"
DEFAULTS=${DEFAULTS:-/etc/default/grub} GRUBS=${GRUBS:-/boot/grub /boot/grub2}	# (others: tests/scripts)
MARK="# xnulinux" ID=xnulinux
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0 $*" >&2; exit 1; }
G=; for d in $GRUBS; do [ ! -e "$d/grub.cfg" ] || { G=$d; break; }; done
[ -n "$G" ] || { echo "no grub.cfg in $GRUBS" >&2; exit 1; }

cut_out() { [ ! -e "$1" ] || sed -i "/^$MARK begin\$/,/^$MARK end\$/d" "$1"; }
again() {	# the menu, from /etc/default/grub
  if type -P update-grub > /dev/null; then update-grub
  elif type -P grub2-mkconfig > /dev/null; then grub2-mkconfig -o "$G/grub.cfg"
  else grub-mkconfig -o "$G/grub.cfg"; fi > /dev/null 2>&1 || { echo "GRUB's menu was not generated" >&2; return 1; }
}
drop_once() { if grep -qs "^$MARK begin" "$G/custom.cfg"; then cut_out "$G/custom.cfg"; grub_editenv "$G/grubenv" unset next_entry; fi; }

case ${1:-} in
  once)
    ARGS=${2:?ARGS}; drop_once
    grep -q 'custom\.cfg' "$G/grub.cfg" || { echo "this GRUB's menu does not read $G/custom.cfg (41_custom): boot always, which writes $DEFAULTS" >&2; exit 1; }
    # GRUB tells the kernel which file it was (BOOT_IMAGE): the first entry with that one is the usual one, not the rescue one
    image=$(tr ' ' '\n' < "$CMDLINE" | sed -n 's/^BOOT_IMAGE=//p' | head -1)
    entry=$(awk -v image="$image" -v args="$ARGS" '
      /^[ \t]*menuentry / { match($0, /^[ \t]*/); pad = substr($0, 1, RLENGTH); text = ""; mine = 0; inside = 1; next }
      inside && $0 == pad "}" { inside = 0; if (mine) { printf "%s", text; exit } next }
      inside && $1 ~ /^linux/ { if ($2 == image) mine = 1; $0 = $0 " " args }
      inside { text = text $0 "\n" }' "$G/grub.cfg")
    [ -n "$image" ] && [ -n "$entry" ] || { echo "no entry in $G/grub.cfg starts the running kernel (BOOT_IMAGE=$image)" >&2; exit 1; }
    printf '%s\n' "$MARK begin" "menuentry 'xnulinux, this boot only' --id $ID {" "$entry" "}" "$MARK end" >> "$G/custom.cfg"
    # GRUB itself forgets the next boot's entry as it takes it, and has to write its environment's file for that
    if grep -q next_entry "$G/grub.cfg" && ! [[ $(findmnt -no FSTYPE -T "$G") =~ ^(btrfs|zfs|f2fs)$ ]] &&
       ! lsblk -snro TYPE "$(findmnt -nvo SOURCE -T "$G")" 2>/dev/null | grep -qE '^(lvm|raid|crypt)'; then
      grub_editenv "$G/grubenv" set next_entry=$ID; echo "the next boot has $ARGS, once"
    else echo "a new entry in GRUB's menu, \"xnulinux, this boot only\", has $ARGS. This GRUB cannot write where it keeps the next boot's entry: pick it in the menu (Esc or Shift as the machine starts, where none is shown)"; fi ;;
  always)
    ARGS=${2:?ARGS}; drop_once
    [ -e "$DEFAULTS" ] || { echo "no $DEFAULTS" >&2; exit 1; }
    cut_out "$DEFAULTS"; printf '%s\n' "$MARK begin" "GRUB_CMDLINE_LINUX=\"\$GRUB_CMDLINE_LINUX $ARGS\"" "$MARK end" >> "$DEFAULTS"
    s=0; again || s=1
    [ $s = 0 ] && grep -qF -- "$ARGS" "$G/grub.cfg" || { cut_out "$DEFAULTS"; echo "GRUB's menu did not get the arguments from $DEFAULTS, which is as it was" >&2; exit 1; }
    echo "every boot has $ARGS" ;;
  remove)
    drop_once
    if grep -qs "^$MARK begin" "$DEFAULTS"; then cut_out "$DEFAULTS"; again; fi ;;
  *) echo "usage: $0 once|always ARGS | remove" >&2; exit 2 ;;
esac
