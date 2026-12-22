#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# This Mac as macOS names it, from the device tree Asahi's boot loader gives Linux: four lines for run.sh, the model
# identifier (Mac14,9), the chip (Apple M2 Pro) and the marketing name (MacBook Pro (14-inch, 2023)).
# The fourth is the panel's height where a MacBook Pro's is shown whole, with its notch (appledrm.show_notch=1 on
# Linux's command line), and 0 where it is not: the number by which macOS knows that screen's shape. The MacBook Airs'
# numbers are not known here.
# The device tree has the board (apple,j414s) and not the identifier: the table is Asahi's list of devices
# (https://asahilinux.org/docs/hw/devices/device-list/), the M1 and M2 Macs. Another board stops with a message
# (run.sh's MODEL=, SOC_NAME= and PRODUCT_NAME= do not need this).
set -euo pipefail
DT=${DT:-/proc/device-tree}; DRM=${DRM:-/sys/class/drm}
BOARD=$(tr '\0' '\n' < "$DT/compatible" | head -1); BOARD=${BOARD#apple,}
FULL=$(tr -d '\0' < "$DT/model"); FULL=${FULL#Apple }
case $BOARD in
  j274) MODEL=Macmini9,1 ;;       j293) MODEL=MacBookPro17,1 ;;   j313) MODEL=MacBookAir10,1 ;;
  j456) MODEL=iMac21,1 ;;         j457) MODEL=iMac21,2 ;;
  j316s) MODEL=MacBookPro18,1 ;;  j316c) MODEL=MacBookPro18,2 ;;  j314s) MODEL=MacBookPro18,3 ;;
  j314c) MODEL=MacBookPro18,4 ;;  j375c) MODEL=Mac13,1 ;;         j375d) MODEL=Mac13,2 ;;
  j413) MODEL=Mac14,2 ;;          j473) MODEL=Mac14,3 ;;          j493) MODEL=Mac14,7 ;;    j415) MODEL=Mac14,15 ;;
  j414c) MODEL=Mac14,5 ;;         j416c) MODEL=Mac14,6 ;;         j414s) MODEL=Mac14,9 ;;   j416s) MODEL=Mac14,10 ;;
  j474s) MODEL=Mac14,12 ;;        j475c) MODEL=Mac14,13 ;;        j475d) MODEL=Mac14,14 ;;  j180d) MODEL=Mac14,8 ;;
  *) echo "$DT/compatible: no Mac model known for the board '$BOARD'" >&2; exit 1 ;;
esac
# Apple's own device trees name the chip only where it tells two Macs of a year apart (/product/product-name)
case $BOARD in
  j314?|j316?|j414?|j416?|j473|j474s|j475?|j180d) NAME=$(sed -E 's/M[0-9]+( Pro| Max| Ultra)?, //' <<< "$FULL") ;;
  j375?) NAME="Mac Studio" ;;
  *) NAME=$FULL ;;
esac
SOC=$(grep -oE 'M[0-9]+( Pro| Max| Ultra)?' <<< "$FULL" | head -1) || { echo "$DT/model: no chip in '$FULL'" >&2; exit 1; }
NOTCH=0
for m in "$DRM"/card*-eDP-*/modes; do
  [ -e "$m" ] || continue	# a desktop Mac, or no display driver
  case $(head -1 "$m") in 3024x1964) NOTCH=1964 ;; 3456x2234) NOTCH=2234 ;; esac
done
printf '%s\n' "$MODEL" "Apple $SOC" "$NAME" "$NOTCH"
