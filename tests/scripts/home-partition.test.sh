#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/bootc/trial: the user's partition on real partition tables (homepart.py), and the whole trial (home-partition.sh with
# its two jobs of the virtual machine) with stand-ins for Apple's tools and tart. A volume is a directory here; the one for
# the home is found by an ID in its partition, so it is on a disk only when homepart.py brought it there.
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/bootc/trial tools/hosted/gui-user.py
P=$T/repo/tools/bootc/trial; HP=$P/homepart.py; W=$T/work; V=$W/tart/vms; mkdir -p "$V/xnulinux" "$T/vols/xnulinux" "$T/guest"

# ---- the partition table. A disk as tart makes it: three APFS partitions, a size that is no whole number of 4K blocks
mkdisk() {	# mkdisk FILE BLOCKSIZE
  python3 - "$1" "$2" <<'PY'
import struct, sys, uuid, zlib
bs, size = int(sys.argv[2]), 50000000 // int(sys.argv[2]) * int(sys.argv[2]) + (0 if sys.argv[2] == '4096' else 512)
n, array = size // bs, 16384 // bs
table, at = bytearray(16384), (1 << 20) // bs
for i, (kind, mb) in enumerate((('69646961-6700-11AA-AA11-00306543ECAC', 4), ('7C3457EF-0000-11AA-AA11-00306543ECAC', 30), ('52637672-7900-11AA-AA11-00306543ECAC', 5))):
    struct.pack_into('<16s16sQQQ', table, i * 128, uuid.UUID(kind).bytes_le, uuid.uuid4().bytes_le, at, at + (mb << 20) // bs - 1, 0); at += (mb << 20) // bs
f = open(sys.argv[1], 'wb'); f.truncate(size)
f.seek(446); f.write(struct.pack('<B3sB3sII', 0, b'\0\2\0', 0xee, b'\xff' * 3, 1, n - 1)); f.seek(510); f.write(b'\x55\xaa')
for me, other, t in ((1, n - 1, 2), (n - 1, 1, n - 1 - array)):
    h = bytearray(struct.pack('<8sIIIIQQQQ16sQIII', b'EFI PART', 0x10000, 92, 0, 0, me, other, 2 + array, n - array - 2, uuid.uuid4().bytes_le, t, 128, 128, zlib.crc32(bytes(table))))
    struct.pack_into('<I', h, 16, zlib.crc32(bytes(h))); f.seek(t * bs); f.write(table); f.seek(me * bs); f.write(h)
f.seek(6 << 20); f.write(b'system' * 1000)
PY
}
whole() {	# whole FILE BLOCKSIZE: both copies of the table are valid and alike, and the partitions apart from each other
  python3 - "$1" "$2" <<'PY'
import os, struct, sys, zlib
bs = int(sys.argv[2]); f = open(sys.argv[1], 'rb'); size = os.path.getsize(sys.argv[1]); seen = []
assert size % bs == 0
for lba in (1, size // bs - 1):
    f.seek(lba * bs); h = f.read(92)
    assert h[:8] == b'EFI PART' and struct.unpack_from('<I', h, 16)[0] == zlib.crc32(h[:16] + bytes(4) + h[20:])
    me, other, first, last = struct.unpack_from('<QQQQ', h, 24); t, n, e, crc = struct.unpack_from('<QIII', h, 72)
    f.seek(t * bs); table = f.read(n * e)
    assert me == lba and other == size // bs - lba and zlib.crc32(table) == crc and (t == 2 or t * bs + n * e == lba * bs)
    seen.append(table)
assert seen[0] == seen[1]
p = sorted(struct.unpack_from('<QQ', table, i * e + 32) for i in range(n) if any(table[i * e:i * e + 16]))
assert len(p) == 4 and all(a[1] < b[0] for a, b in zip(p, p[1:])) and p[0][0] >= first and p[-1][1] <= last
f.seek(446 + 12); assert struct.unpack('<I', f.read(4))[0] == size // bs - 1
PY
}
part() { python3 -c 'import sys; f = open(sys.argv[1], "rb"); f.seek(int(sys.argv[2])); sys.stdout.buffer.write(f.read(int(sys.argv[3])))' "$@"; }
for bs in 512 4096; do
  A=$T/a$bs B=$T/b$bs; mkdisk "$A" $bs; mkdisk "$B" $bs; before=$(part "$B" 1048576 40894464 | cksum)
  a=$(python3 "$HP" add "$A" 1); set -- $a
  check "$bs-byte blocks: a fourth partition of 1 GiB, on a whole MiB" [ "$1 $(($2 % 1048576)) $3" = "4 0 1073741824" ]
  check '... in a table that is whole' whole "$A" $bs
  python3 -c 'import sys; f = open(sys.argv[1], "r+b"); a, n = int(sys.argv[2]), int(sys.argv[3])
for o, d in ((0, b"start"), (300 << 20, b"middle"), (n - 3, b"end")): f.seek(a + o); f.write(d)' "$A" "$2" "$3"
  b=$(python3 "$HP" carry "$B" "$A"); check '... carried to another disk, whose table is whole' whole "$B" $bs
  check '... every byte of it' [ "$(part "$A" "$2" "$3" | cksum)" = "$(set -- $b; part "$B" "$2" "$3" | cksum)" ]
  check "... and the other disk's own partitions as they were" [ "$(part "$B" 1048576 40894464 | cksum)" = "$before" ]
  check '... a second one is refused' not python3 "$HP" add "$B" 1
done 2> /dev/null
python3 -c 'import sys; f = open(sys.argv[1], "r+b"); f.seek(1024); f.write(b"x")' "$T/a512"
check 'a damaged table is refused' eval '! python3 "$HP" show "$T/a512" 2> /dev/null'

# ---- the Mac
stub uname <<'EOF'
case $1 in -s) echo Darwin ;; -m) echo arm64 ;; esac
EOF
stub id <<'EOF'
case $1 in -un) echo xnu ;; *) echo 501 ;; esac
EOF
stub df <<'EOF'
case $1 in -k) printf 'x\n/dev/d 0 0 209715200 0%% /\n' ;; *) cat "$T/home.df" ;; esac
EOF
stub uuidgen <<< 'echo TOKEN-$$'
mkdir "$T/py"; echo 'import os; os.chown = lambda *a, **k: None' > "$T/py/sitecustomize.py"	# (the test is no root)
stub sudo <<'EOF'
[ "$1" != -n ] || shift; [ "$1" != -v ] || exit 0; PYTHONPATH=$T/py exec "$@"
EOF
stub chown <<< ':'
stub ditto <<< 'cp -R "$1" "$2"'
stub hdiutil <<'EOF'
case $1 in
  attach) [ ! -e "$T/attached" ] || exit 1; echo "${!#}" > "$T/attached"; printf '/dev/disk8 GUID_partition_scheme\n/dev/disk8s2 Apple_APFS\n' ;;
  detach) [ ! -s "$T/mounts" ] || exit 1; rm "$T/attached" ;;
esac
EOF
# volumes: disk9s1 Data and disk9s5 the system in partition 2 (directories beside the disk), disk10s1 the home's
stub diskutil <<'EOF'
img=$(cat "$T/attached"); vm=$(basename "$(dirname "$img")"); touch "$T/mounts"
h=($(python3 "$T/repo/tools/bootc/trial/homepart.py" show "$img" 2>/dev/null)); id=
[ ${#h[@]} = 0 ] || id=$(python3 -c 'import sys; f = open(sys.argv[1], "rb"); f.seek(int(sys.argv[2])); print(f.read(16).strip(b"\0").decode())' "$img" "${h[1]}")
dir() { case $1 in disk9s1) echo "$T/vols/$vm/data" ;; disk9s5) echo "$T/vols/$vm/sys" ;; disk10s1) echo "$T/vols/$id" ;; esac; }
case $1 in
  list) printf '   1: APFS Volume Data 1 GB disk9s1\n   5: APFS Volume Macintosh HD 1 GB disk9s5\n'; [ -z "$id" ] || echo '   1: APFS Volume XnuHome 1 GB disk10s1' ;;
  info) case $2 in
      disk9s1) printf '   Volume Name:   Data\n   APFS Physical Store:   disk8s2\n' ;;
      disk9s5) printf '   Volume Name:   Macintosh HD\n   APFS Physical Store:   disk8s2\n' ;;
      disk10s1) printf '   Volume Name:   XnuHome\n   APFS Physical Store:   disk8s4\n   Volume UUID:   %s\n' "$id" ;;
    esac ;;
  apfs) [ "$2 $3 $4" = "create /dev/disk8s${h[0]} XnuHome" ] || exit 1
    id=home$$; mkdir "$T/vols/$id"; python3 -c 'import sys; f = open(sys.argv[1], "r+b"); f.seek(int(sys.argv[2])); f.write(sys.argv[3].encode())' "$img" "${h[1]}" "$id" ;;
  mount) v=${!#}; while [ "$1" != -mountPoint ]; do shift; done; rmdir "$2"; ln -s "$(dir "$v")" "$2"; echo "$2" >> "$T/mounts" ;;
  unmount) [ "$2" != force ] || shift; [ -L "$2" ] || exit 1; rm "$2"; mkdir "$2"; grep -vxF "$2" "$T/mounts" > "$T/m"; mv "$T/m" "$T/mounts" ;;
esac
EOF
# tart: a clone, and a start, which runs the two jobs as launchd would, if they are where they should be
stub tart <<'EOF'
case $1 in
  clone) mkdir "$TART_HOME/vms/$3"; cp "$TART_HOME/vms/$2/disk.img" "$TART_HOME/vms/$3/"; cp -R "$T/vols/$2" "$T/vols/$3" ;;
  delete) rm -r "${TART_HOME:?}/vms/$2" "${T:?}/vols/$2" ;;
  run) vm=${!#}; [ ! -e "$T/attached" ] || exit 1
    D=$T/vols/$vm/data; export XNUTRIAL=$D/Library/xnutrial D; . "$XNUTRIAL/env"
    [ -s "$D/Library/LaunchDaemons/xnutrial.daemon.plist" ] && [ -s "$D/Library/LaunchAgents/xnutrial.agent.plist" ] || exit 1
    export HOMEVOL=$T/vols/$HOME_UUID; rm -f "$T/home.mounted"; export PATH=$T/guest:$PATH
    record=$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["home"][0])' "$D/private/var/db/dslocal/nodes/Default/users/xnu.plist"); export record
    /bin/bash "$XNUTRIAL/guest-daemon.sh" & d=$!
    if [ ! -e "$T/no-login" ]; then
      case $record,$WAY in /Users/xnu,control) h=$D/Users/xnu dev=disk9s1 ;; *) h=$HOMEVOL/xnu dev=disk10s1 ;; esac
      while [ "$WAY" != control ] && [ ! -e "$T/home.mounted" ]; do sleep 0.1; done
      printf 'x\n/dev/%s 0 0 0 0%% x\n' $dev > "$T/home.df"
      HOME=$h SETTLE=0 /bin/bash "$XNUTRIAL/guest-agent.sh"
      sed -i.bak "s,^home=.*,home=$record," "$XNUTRIAL/out/agent.txt"
    fi
    wait $d ;;
esac
EOF
# ---- the virtual machine's macOS
g() { stub "$1" "$T/guest"; }
g sysctl <<< 'echo "{ sec = $(($(date +%s) - 20)), usec = 0 } x"'
g diskutil <<'EOF'
case $1,$2 in
  info,home*|info,/dev/disk10s1) printf '   Device Node:   /dev/disk10s1\n   Volume Name:   XnuHome\n' ;;
  info,*) printf '   Volume Name:   Data\n' ;;
  mount,*) touch "$T/home.mounted" ;;
esac
EOF
g mount <<'EOF'
[ $# = 0 ] || { touch "$T/home.mounted"; exit; }
[ ! -e "$T/system-mounts" ] || touch "$T/home.mounted"
echo '/dev/disk9s1 on /System/Volumes/Data (apfs, local)'; [ ! -e "$T/home.mounted" ] || echo '/dev/disk10s1 on /there (apfs, local)'
EOF
g dscl <<< 'echo "NFSHomeDirectory: $record"'
g stat <<'EOF'
case $2 in %u) echo 501 ;; '%u %Lp') echo "501 $(python3 -c 'import os, sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$3")" ;; esac
EOF
g xattr <<< 'case $1 in -w) echo "$3" > "$4.xattr" ;; -p) cat "$3.xattr" ;; esac'
g defaults <<< 'f=$HOME/Library/Preferences/$2; case $1 in write) echo "$4" > "$f" ;; read) cat "$f" ;; esac'
g security <<< 'f=$HOME/Library/keychain; case $1 in add*) echo "${!#}" > "$f" ;; find*) [ ! -e "$T/keychain-asks" ] || exec sleep 60; cat "$f" ;; esac'
g pgrep <<< 'case ${!#} in Dock|Finder) exit 0 ;; *) exit 1 ;; esac'
g ps <<< 'echo "1 xnu /System/Finder"'
for c in log sw_vers shutdown; do g $c <<< ':'; done

# the installed virtual machine: a disk, and its two volumes
mkdisk "$V/xnulinux/disk.img" 512; touch "$W/installed"
b=$T/vols/xnulinux; mkdir -p "$b/data/private/var/db/dslocal/nodes/Default/users" "$b/data/private/var/db/dslocal/nodes/Default/groups" "$b/data/Library/Preferences" "$b/data/Users" \
  "$b/sys/System/Library/User Template/Non_localized/Library" "$b/sys/System/Library/CoreServices"
python3 -c 'import plistlib, sys; plistlib.dump({"ProductVersion": "27.3", "ProductBuildVersion": "26C62"}, open(sys.argv[1], "wb"))' "$b/sys/System/Library/CoreServices/SystemVersion.plist"
state() { (cd "$T" && find vols/xnulinux work/tart/vms/xnulinux -type f -exec cksum {} + | LC_ALL=C sort); }
BEFORE=$(state)
trial() { : > "$T/calls"; SETTLE=0 WAIT=${WAIT:-20} within 60 /bin/bash "$P/home-partition.sh" --work "$W" "$@" > "$T/out" 2>&1; }
says() { grep -qE -- "$1" "$W/home-trial/summary.txt"; }

touch "$T/system-mounts"; trial; s=$?; [ $s = 0 ] || cat "$T/out"
check 'the whole trial runs' [ $s = 0 ]
for n in control-first volume-first volume-second users-first users-second; do check "$n: ok" says "^ok    $n:"; done
[ "$(grep -c '^ok' "$W/home-trial/summary.txt")" = 5 ] || { cat "$W/home-trial/summary.txt"; cat "$W"/home-trial/*/agent.{txt,err}; }
check 'the installed virtual machine is as it was' [ "$(state)" = "$BEFORE" ]
check '... and never started' not called '^tart run .*xnulinux$'
check "the trial's are gone, and nothing stays mounted or attached" eval '[ "$(ls "$V")" = xnulinux ] && [ ! -s "$T/mounts" ] && [ ! -e "$T/attached" ]'
check 'who mounted the partition is in the summary' says 'mounted by the system: /there'
rm "$T/system-mounts"; trial --ways users
check 'a partition the system does not mount: the job does, and says so' eval 'says "^ok    users-second" && says "mounted by this job"'
check "an earlier run's results stay" eval 'ls -d "$W"/home-trial.2*/control-first > /dev/null'
touch "$T/no-login"; WAIT=2 trial --ways volume; s=$?
check 'no login: said so, and no second system' eval '[ $s = 0 ] && says "^FAIL  volume-first: no login" && says "volume-second: not tried" && says "no report from a login"'
rm "$T/no-login"; touch "$T/keychain-asks"; sed -i.bak 's/limited 20/limited 1/' "$P/guest-agent.sh"; trial --ways control
check 'a question of the keychain does not hold it up, and is a failure' says '^FAIL  control-first: keychain=no$'
rm "$T/keychain-asks"; stub ditto <<< 'exit 1'; trial --ways volume; s=$?
check 'an error in the middle: nothing stays mounted or attached, no virtual machine left' eval '[ $s != 0 ] && [ "$(ls "$V")" = xnulinux ] && [ ! -s "$T/mounts" ] && [ ! -e "$T/attached" ]'
rm "$W/installed"; trial; s=$?
check 'no installed virtual machine: nothing is done' eval '[ $s != 0 ] && grep -q prepare.sh "$T/out" && not called "^(tart|sudo) "'
finish
