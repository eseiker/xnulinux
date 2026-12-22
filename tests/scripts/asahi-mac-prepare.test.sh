#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# tools/asahi/mac/prepare.sh with stand-ins for Apple's tools, tart, the downloads and scripts/mk-macvm-disk.sh: what it asks
# before it does anything, what it leaves in its output directory, that a stopped run goes on, and that it writes nowhere
# but in its two directories.
. "$(dirname "$0")/lib.sh"
sandbox_repo tools/asahi/mac
P=$T/repo/tools/asahi/mac/prepare.sh; W=$T/work; O=$T/drive/out; mkdir -p "$T/drive"
stub uname <<'EOF'
case $1 in -s) echo Darwin ;; -m) echo arm64 ;; esac
EOF
stub id <<< 'echo 501'
stub sw_vers <<< 'echo 27.3'
stub sysctl <<< 'echo Apple M2 Pro'
stub xcode-select <<< 'echo /CLT'
stub df <<'EOF'
printf 'Filesystem 1024-blocks Used Available\n/dev/%s 0 0 %s\n' "$(case ${!#} in (*drive*) echo diskD ;; (*) echo diskW ;; esac)" "$(cat "$T/free")"
EOF
stub diskutil <<< 'echo "$3"'
stub plutil <<'EOF'
case $(cat) in *diskD) cat "$T/drivefs" ;; *) echo apfs ;; esac
EOF
stub shasum <<'EOF'
shift 2; exec python3 -c 'import hashlib, sys
sha = lambda f: hashlib.sha256(open(f, "rb").read()).hexdigest()
if sys.argv[1] != "-c":
    [print(sha(f) + "  " + f) for f in sys.argv[1:]]' "$@"
EOF
stub sudo <<< ':'
stub codesign <<< ':'
# the downloads: the image (its "kernelcache" is what im4p.py's stand-in copies out of it), the plugin, tart
stub curl <<'EOF'
while [ $# -gt 1 ]; do [ "$1" != -o ] || out=$2; shift; done
case $1 in
  *.ipsw) echo kernelcache > "$out" ;;
  *SHA256SUMS) echo 'x  XnuCpuMetal.bundle.tar.gz' > "$out" ;;
  *tart.tar.gz) cp "$T/tart.tar.gz" "$out" ;;
  *XnuCpuMetal*) cp "$T/metal.tar.gz" "$out" ;;
esac
EOF
mkdir -p "$T/pack/tart.app/Contents/MacOS" "$T/pack/XnuCpuMetal.bundle/Contents"; echo x > "$T/pack/XnuCpuMetal.bundle/Contents/Info.plist"
cat > "$T/pack/tart.app/Contents/MacOS/tart" <<EOF
#!/bin/bash
echo "tart \$*" >> "$T/calls"; [ ! -e "$T/tart-fails" ] || exit 1
mkdir -p "\$TART_HOME/vms/\$2"; echo installed > "\$TART_HOME/vms/\$2/disk.img"
EOF
chmod +x "$T/pack/tart.app/Contents/MacOS/tart"
tar -C "$T/pack" -czf "$T/tart.tar.gz" tart.app; tar -C "$T/pack" -czf "$T/metal.tar.gz" XnuCpuMetal.bundle
# the restore image named by macos.json, whose kernelcache's sha256 is the stand-in's
python3 -c 'import hashlib, json, sys
m = json.load(open(sys.argv[1])); m["kernelcache_sha256"] = hashlib.sha256(b"kernelcache\n").hexdigest()
json.dump(m, open(sys.argv[1], "w"))' "$T/repo/scripts/apple-kc/macos.json"
printf 'import shutil, sys\nif sys.argv[1].startswith("https:"): open(sys.argv[2], "w").write("kernelcache\\n")\nelse: shutil.copy(sys.argv[1], sys.argv[2])\n' > "$T/repo/scripts/apple-kc/im4p.py"
cat > "$T/repo/scripts/mk-macvm-disk.sh" <<EOF
#!/bin/bash
echo "mk-macvm-disk SRC=\$SRC GPU=\$GPU" >> "$T/calls"; mkdir "\$OUT_DIR"
python3 -c 'import sys; f = open(sys.argv[1], "wb"); f.write(b"disk"); f.seek(64 << 20); f.write(b"end")' "\$OUT_DIR/mac.img"
printf 'ROOT_UUID=r\nBOOT_UUID=b\nMACOS=%s\n' "\$(cat "$T/macos")" > "\$OUT_DIR/mac.conf"; echo trust > "\$OUT_DIR/trustcache.bin"
EOF
echo 27.3 > "$T/macos"; echo $((200 << 20)) > "$T/free"; echo exfat > "$T/drivefs"
unset TART_HOME
# (a tart installed on this machine must not be found: the system's own directories alone)
prepare() { : > "$T/calls"; printf '%s\n' "$ANSWER" | PATH=$T/bin:/usr/bin:/bin:/usr/sbin /bin/bash "$P" --work "$W" "$@" > "$T/out" 2>&1; }
says() { grep -q -- "$1" "$T/out"; }

ANSWER=y
prepare --check --out "$O"; s=$?
[ $s = 0 ] || cat "$T/out"
check '--check: a Mac with all it takes' [ $s = 0 ]
check '... and nothing made, asked or downloaded' eval '[ ! -e "$W" ] && [ ! -e "$O" ] && not called "^(sudo|curl|tart) "'
echo $((50 << 20)) > "$T/free"; prepare --out "$O"; s=$?
check 'too little room stops it before anything' eval '[ $s != 0 ] && says "100 wanted" && [ ! -e "$W" ]'
echo $((200 << 20)) > "$T/free"; echo msdos > "$T/drivefs"; prepare --out "$O"; s=$?
check 'a FAT32 drive is refused' eval '[ $s != 0 ] && says "exFAT" && [ ! -e "$W" ]'
echo exfat > "$T/drivefs"
for ANSWER in n ''; do
  prepare --out "$O"; s=$?
  check "the answer '$ANSWER' to its question: nothing is done" eval '[ $s != 0 ] && [ ! -e "$W" ] && not called "^(sudo|curl) "'
done
ANSWER=y
touch "$T/tart-fails"; prepare --out "$O"; s=$?
check 'tart failing stops it, with a reason to look for' eval '[ $s != 0 ] && says "tart did not install it" && [ ! -e "$O" ]'
rm "$T/tart-fails"; prepare --out "$O"; s=$?
check 'run again, it goes on' [ $s = 0 ]
check '... with no second download' not called '^curl '
check '... the disk made from the virtual machine in the work directory, with the plugin' called "^mk-macvm-disk SRC=$W/tart/vms/xnulinux/disk.img GPU=$W/XnuCpuMetal.bundle"
check 'the output: the five files' [ "$(ls "$O" | LC_ALL=C sort | tr '\n' ' ')" = 'SHA256SUMS kernelcache mac.conf mac.tar trustcache.bin ' ]
check '... the disk in the tar whole, its holes left out' eval 'mkdir "$T/x" && tar -C "$T/x" -xf "$O/mac.tar" && cmp "$T/x/mac.img" "$W/disk/mac.img" && [ "$(wc -c < "$O/mac.tar")" -lt 9000000 ]'
check '... and each file as its sum says' python3 -c 'import hashlib, os, sys
os.chdir(sys.argv[1]); l = [x.split() for x in open("SHA256SUMS")]
assert len(l) == 4 and all(hashlib.sha256(open(f, "rb").read()).hexdigest() == h for h, f in l)' "$O"
# (Library/Caches: what macOS's own python3 leaves in any home directory)
left=$(cd "$HOME" && find . -type f ! -path './Library/Caches/*'); [ -z "$left" ] || echo "in the home directory: $left"
check 'nothing in the home directory' [ -z "$left" ]
prepare --out "$O"; s=$?
check 'an output directory that is whole is not written over' eval '[ $s != 0 ] && says "whole already"'

W=$T/work2; O=$T/drive/out2; echo vm > "$T/vm.img"; prepare --out "$O" --disk "$T/vm.img" --metal none; s=$?
check 'a virtual machine that is there: no tart' eval '[ $s = 0 ] && not called "^tart " && called "^mk-macvm-disk SRC=$T/vm.img GPU=$"'
W=$T/work3; O=$T/drive/out3; echo 26.1 > "$T/macos"; prepare --out "$O" --disk "$T/vm.img" --metal none; s=$?
check '... of another macOS than the kit: refused' eval '[ $s != 0 ] && says "26.1" && [ ! -e "$O" ]'
finish
