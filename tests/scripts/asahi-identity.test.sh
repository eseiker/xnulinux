#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/host/identity.sh over a stand-in device tree: the model identifier, the chip and the marketing name of the
# Mac it describes, and a stop with a message for a board or a name it does not know.
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/asahi/host/identity.sh
export DT=$T/dt DRM=$T/drm; mkdir -p "$DT" "$DRM/card1-eDP-1"
modes() { printf '%s\n' "$@" > "$DRM/card1-eDP-1/modes"; }
tree() { printf 'apple,%s\0apple,%s\0apple,arm-platform\0' "$1" "$2" > "$DT/compatible"; printf '%s\0' "$3" > "$DT/model"; }
identity() { /bin/bash "$T/repo/tools/asahi/host/identity.sh" > "$T/out" 2> "$T/err"; }
says() { [ "$(cat "$T/out")" = "$(printf '%s\n' "$@")" ]; }

tree j414s t6020 'Apple MacBook Pro (14-inch, M2 Pro, 2023)'; identity
check 'an M2 Pro MacBook Pro' says Mac14,9 'Apple M2 Pro' 'MacBook Pro (14-inch, 2023)' 0
modes 3024x1890 1920x1200; identity
check '... its panel without the notch rows' eval '[ "$(tail -1 "$T/out")" = 0 ]'
modes 3024x1964 3024x1890; identity
check '... its panel shown whole' eval '[ "$(tail -1 "$T/out")" = 1964 ]'
rm "$DRM/card1-eDP-1/modes"
tree j314s t6000 'Apple MacBook Pro (14-inch, M1 Pro, 2021)'; identity
check 'an M1 Pro one' says MacBookPro18,3 'Apple M1 Pro' 'MacBook Pro (14-inch, 2021)' 0
tree j313 t8103 'Apple MacBook Air (M1, 2020)'; identity
check 'a chip with no suffix' says MacBookAir10,1 'Apple M1' 'MacBook Air (M1, 2020)' 0

tree j375c t6001 'Apple Mac Studio (M1 Max, 2022)'; identity
check 'a Mac Studio, whose name has no year' says Mac13,1 'Apple M1 Max' 'Mac Studio' 0

tree j999 t9999 'Apple MacBook Pro (M2, 2099)'; identity; s=$?
check 'an unknown board stops it' test $s != 0
check '... naming the board, and nothing on its output' eval 'grep -q "j999" "$T/err" && [ ! -s "$T/out" ]'
tree j414s t6020 'Apple Mac'; identity; s=$?
check 'a name without a chip stops it' test $s != 0
check '... saying so' grep -q "no chip in 'Mac'" "$T/err"
finish
