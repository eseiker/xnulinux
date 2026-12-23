#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Arguments for the kernel where /boot/loader/entries is not GRUB's of a system of packages (that is boot-once.sh's own
# part): a system whose /usr is an image's (bootc, on composefs or ostree), with GRUB or systemd-boot, and any with
# systemd-boot or a boot loader compatible with it. As root:
#   entries.sh once ARGS     an entry beside the booted one, with ARGS, for the next boot only. xnulinux-boot-once.service
#                            removes it at that boot: bootc expects no entry but its own, and `bootc rollback` stops at one
#   entries.sh always ARGS   ARGS in every entry. An update of the image keeps them: bootc and ostree copy the booted
#                            entry's options into the new one
#   entries.sh done          the unit's: the entry of `once` away
#   entries.sh remove        that and what `always` wrote
# grubby writes the entries, wherever they are: this finds the directory. (`bootc loader-entries` is for ostree only.) On a
# distribution without grubby (Debian's, Arch's) this writes them itself, as grubby does. A unified kernel image has its
# arguments inside, and no entry this could write them in.
set -euo pipefail
D=$(cd "$(dirname "$(readlink -f "$0")")" && pwd); . "$D/distro.sh"
VAR=${VAR:-/var/lib/xnulinux/boot} UNITS=${UNITS:-/etc/systemd/system} ALWAYS=${ALWAYS:-/etc/xnulinux-boot-args}	# (others: tests/scripts)
BOOTS=${BOOTS:-/boot /sysroot/boot /efi /boot/efi} RUN=${RUN:-/run} KERNEL_CMDLINE=${KERNEL_CMDLINE:-/etc/kernel/cmdline}
NAME=0-xnulinux TITLE="xnulinux, this boot only" UNIT=xnulinux-boot-once.service
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0 $*" >&2; exit 1; }
for c in lsblk findmnt; do type -P $c > /dev/null || { echo "this system lacks $c" >&2; exit 1; }; done
# the boot partition is often mounted read-only, or not at all: what is mounted here is seen by nothing else, and gone at the end
[ -n "${ENTRIES_NS:-}" ] || exec env ENTRIES_NS=1 unshare -m bash "$0" "$@"

# the booted entry is the one with this image's argument (ostree=) or digest (composefs=), or else the running kernel's
word() { tr ' ' '\n' < "$CMDLINE" | grep -E "$1" | head -1; }
BOOTED=$(word '^ostree=') || true
[ -n "$BOOTED" ] || BOOTED=$(word '^composefs(\.digest)?=' | grep -oE '[0-9a-f]{64,128}') || BOOTED=$(uname -r)
# (Arch's entries name no version: systemd-boot says which one it booted, in UTF-16 after the variable's attributes)
SELECTED=$(cat "$EFIVARS"/LoaderEntrySelected-* 2>/dev/null | tail -c +5 | tr -d '\0') || true
booted_in() {
  { grep -lF -- "$BOOTED" "$1"/loader/entries/*.conf 2>/dev/null; [ -z "$SELECTED" ] || ls "$1/loader/entries/$SELECTED" 2>/dev/null; } |
    grep -v "/$NAME.conf\$" | head -1
}

find_boot() {	# BOOT: the directory with loader/entries, writable; ENTRY: the booted one's file
  local d part at
  ENTRY=
  for d in $BOOTS; do ENTRY=$(booted_in "$d") || true; [ -z "$ENTRY" ] || { BOOT=$d; break; }; done
  if [ -z "$ENTRY" ]; then	# an EFI system or an extended boot loader partition that nothing mounted
    at=$(mktemp -d); mount -t tmpfs xnulinux "$at"; mkdir "$at/boot"
    for part in $(lsblk -rno PATH,PARTTYPE | awk 'tolower($2) ~ /^(c12a7328-f81f-11d2-ba4b-00a0c93ec93b|bc13c2ff-59e6-4262-a352-b275fd6f7172)$/ { print $1 }'); do
      mount "$part" "$at/boot" || continue
      ENTRY=$(booted_in "$at/boot") || true; [ -z "$ENTRY" ] || { BOOT=$at/boot; break; }
      umount "$at/boot"
    done
  fi
  [ -n "$ENTRY" ] || { echo "no boot entry of the booted system ($BOOTED) in $BOOTS or on a boot partition" >&2; exit 1; }
  [ -w "$BOOT/loader/entries" ] || mount -o remount,rw "$(findmnt -no TARGET -T "$BOOT")"
  GRUB=grub2; [ ! -d "$BOOT/grub" ] || [ -d "$BOOT/grub2" ] || GRUB=grub
  grep -q '^options[[:space:]]' "$ENTRY" || { echo "$ENTRY has no options: a unified kernel image, whose arguments are inside it. They have to go into the image: ${ARGS:-}" >&2; exit 1; }
}

by_hand() {	# by_hand FILE GRUBBY'S-OPTION: the file's options line (or, in /etc/kernel/cmdline, the only one)
  awk -v args="${2#*=}" -v add="$([[ $2 != --args=* ]] || echo 1)" '
    BEGIN { n = split(args, a, " "); for (i = 1; i <= n; i++) { whole[a[i]]; sub("=.*", "", a[i]); name[a[i]] } }
    FILENAME ~ /\.conf$/ && $1 != "options" { print; next }
    { line = ""
      for (i = 1; i <= NF; i++) { k = $i; sub("=.*", "", k); if (!($i in whole) && !(add && k in name)) line = line (line == "" ? "" : " ") $i }
      print line (add && !done++ ? " " args : "") }' "$1" > "$1.new"
  cat "$1.new" > "$1"; rm -f "$1.new"
}

options() {	# options KERNEL GRUBBY'S-OPTION...: grubby's --update-kernel, whose status is 0 whatever happens (what it says of a
  local said f	# GRUB that is not there is shown only where the entries did not come out right)
  if ! type -P grubby > /dev/null; then
    case $1 in
      TITLE=*) by_hand "$BOOT/loader/entries/$NAME.conf" "$2" ;;
      ALL) for f in "$BOOT"/loader/entries/*.conf; do by_hand "$f" "$2"; done
        # (what the entries of kernels installed later are made with; without that file, it is this boot's own)
        if ! image_host && [ -e "$KERNEL_CMDLINE" ]; then by_hand "$KERNEL_CMDLINE" "$2"; fi ;;
    esac
    sync -f "$BOOT/loader/entries"; return
  fi
  said=$(grubby -b "$BOOT/loader/entries" --env="$BOOT/$GRUB/grubenv" --update-kernel="$@" 2>&1) || true
  sync -f "$BOOT/loader/entries"; echo "$said"
}
every() {	# every GRUBBY'S-OPTION: every entry's. (ALL is that and /etc/kernel/cmdline, for the kernels of packages to come)
  local i=0 f
  if ! image_host || ! type -P grubby > /dev/null; then options ALL "$1"; return; fi
  for f in "$BOOT"/loader/entries/*.conf; do options $((i++)) "$1"; done
}
has() { [ "$(sed -nE 's/^options[[:space:]]//p' "$1" | tr ' ' '\n' | grep -cxF -f <(tr ' ' '\n' <<< "$2"))" -ge "$(wc -w <<< "$2")" ]; }	# has FILE ARGS

settled() {	# an update that waits for the shutdown writes the entries again then, from what they were
  [ ! -e "$RUN/composefs/staged-deployment" ] && [ ! -e "$RUN/ostree/staged-deployment" ] ||
    { echo "an update of the image waits for the next boot, and would undo this: reboot into it first" >&2; exit 1; }
}

oneshot() {	# oneshot ID, or "": the next boot's entry. Status 1: the boot loader takes none
  if one_shot_loader; then bootctl set-oneshot "${1:+$1.conf}"
  elif grep -qs next_entry "$BOOT/$GRUB/grub.cfg"; then
    if [ -n "$1" ]; then grub_editenv "$BOOT/$GRUB/grubenv" set next_entry="$1"; else grub_editenv "$BOOT/$GRUB/grubenv" unset next_entry; fi
  else return 1; fi	# (bootupd's own grub.cfg does not read next_entry)
}

drop_once() {
  if [ -e "$BOOT/loader/entries/$NAME.conf" ]; then rm -f "${BOOT:?}/loader/entries/${NAME:?}.conf"; oneshot "" || true; fi
  if [ -e "$UNITS/$UNIT" ]; then systemctl disable -q "$UNIT"; rm -f "${UNITS:?}/${UNIT:?}"; systemctl daemon-reload; fi
}

case ${1:-} in
  once)
    ARGS=${2:?ARGS}; settled; find_boot
    mkdir -p "$VAR"; install -m 755 "$D/entries.sh" "$VAR/entries.sh"; install -m 644 "$D/distro.sh" "$VAR/distro.sh"
    cat > "$UNITS/$UNIT" <<EOF
[Unit]
Description=xnulinux: the boot entry for one boot, taken away after it

[Service]
Type=oneshot
ExecStart=/bin/bash $VAR/entries.sh done

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload; systemctl enable -q "$UNIT"
    # last in either loader's order (GRUB's: the file's name; systemd-boot's: sort-key), so that it is never the default one
    new=$BOOT/loader/entries/$NAME.conf
    { grep -vE '^(title|sort-key)[[:space:]]' "$ENTRY"; echo "title $TITLE"; echo "sort-key zz-xnulinux"; } > "$new"
    said=$(options "TITLE=$TITLE" --args="$ARGS")
    has "$new" "$ARGS" || { drop_once; echo "the arguments were not added: $said" >&2; exit 1; }
    if one_shot_loader || grep -qs next_entry "$BOOT/$GRUB/grub.cfg"; then
      oneshot $NAME || { drop_once; echo "the next boot could not be set: where the firmware's variables cannot be written, \`always\` does without" >&2; exit 1; }
      echo "the next boot has $ARGS, once"
    else echo "a new boot entry, \"$TITLE\", has $ARGS. This GRUB takes no entry for one boot from here: pick it in its menu at the next boot"; fi ;;
  always)
    ARGS=${2:?ARGS}; settled; find_boot; drop_once
    [ ! -e "$ALWAYS" ] || every --remove-args="$(cat "$ALWAYS")" > /dev/null
    said=$(every --args="$ARGS"); echo "$ARGS" > "$ALWAYS"
    for f in "$BOOT"/loader/entries/*.conf; do has "$f" "$ARGS" || { echo "$f did not get the arguments: $said" >&2; exit 1; }; done
    echo "every boot has $ARGS" ;;
  done) find_boot; drop_once ;;
  remove)
    settled; find_boot; drop_once
    if [ -e "$ALWAYS" ]; then
      said=$(every --remove-args="$(cat "$ALWAYS")")
      ! has "$ENTRY" "$(cat "$ALWAYS")" || { echo "the arguments were not taken away: $said" >&2; exit 1; }
      rm -f "$ALWAYS"
    fi ;;
  *) echo "usage: $0 once|always ARGS | done | remove" >&2; exit 2 ;;
esac
