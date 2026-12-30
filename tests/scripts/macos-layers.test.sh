#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/layers: layers.py on made-up files (tests/macos-layers/test_layers.py), and what export.sh and disk.sh refuse
# before they touch anything. The disks themselves need root and HFS+: tests/macos-layers/disk.sh.
. "$(dirname "$0")/lib.sh"
D=$REPO/tools/asahi/layers
for s in export disk; do check "$s.sh syntax ok" bash -n "$D/$s.sh"; done
check 'layers.py' python3 -B "$REPO/tests/macos-layers/test_layers.py"
stub id <<'EOF'
echo 0
EOF
stub uname <<'EOF'
echo "${OS:-Linux}"
EOF
stub modprobe <<'EOF'
[ -z "${NO_HFSPLUS:-}" ]
EOF
for c in losetup mkfs.hfsplus mount umount sgdisk truncate hdiutil sudo diskutil; do stub $c <<'EOF'
exit 1
EOF
done
touched() { called '^(losetup|mkfs.hfsplus|mount|umount|sgdisk|truncate|hdiutil|sudo|diskutil) '; }
refuses() { local why=$1; shift; not "$@" > "$T/out" 2>&1 && grep -q "$why" "$T/out"; }	# refuses WHY COMMAND...
mkdir "$T/l" "$T/none" "$T/old"; : > "$T/l/10.tar"; echo t > "$T/l/trustcache.bin"; echo t > "$T/old/trustcache.bin"; echo not-a-disk > "$T/old/mac.img"
check 'disk.sh without arguments says how' refuses 'disk.sh new' bash "$D/disk.sh"
check 'disk.sh keeps an OUT_DIR that is there' refuses 'there already' bash "$D/disk.sh" new "$T/old" "$T/l"
check 'disk.sh wants layers' refuses 'no \*.tar' bash "$D/disk.sh" new "$T/new" "$T/none"
check 'disk.sh wants a trust cache' refuses 'no trustcache.bin' bash "$D/disk.sh" new "$T/new" "$T/l/10.tar"
check 'disk.sh says when Linux has no hfsplus' refuses 'no hfsplus' env NO_HFSPLUS=1 bash "$D/disk.sh" new "$T/new" "$T/l"
check 'disk.sh looks at the old disk before it copies it' refuses 'no GUID partition table' bash "$D/disk.sh" update "$T/old" "$T/new" "$T/l"
check 'export.sh runs on a Mac only' refuses 'on a Mac' bash "$D/export.sh" "$T/old" "$T/new"
check 'export.sh wants prepare.sh to have run' refuses 'mac.conf' env OS=Darwin bash "$D/export.sh" "$T/old" "$T/new"
check 'none of them touched a disk' not touched
check 'none of them left an output' [ ! -e "$T/new" ]
finish
