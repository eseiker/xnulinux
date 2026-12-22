#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# In the hosted macOS, as root (notch.py sends it there): what macOS makes of the display, now and in the boots before.
echo "== system"; sw_vers; uptime; sysctl kern.bootargs hw.model
echo "== /product"; ioreg -p IODeviceTree -n product -r -d 1 | grep -iE 'artwork|occluded|product'
echo "== display service"; ioreg -r -d 1 -c AppleParavirtDisplay | grep -E 'external|ParavirtDisplayPrefs|IOMFBUUID|primary|PowerManagement|Transport|NormalModeActive'
echo "== processes"; ps axo pid,etime,comm | grep -E 'WindowServer|loginwindow|Dock$'
echo "== NSScreen"
U=$(stat -f %u /dev/console); N=$(id -un "$U")
JS='ObjC.import("AppKit"); var o=[], a=$.NSScreen.screens; for (var i=0;i<a.count;i++){var s=a.objectAtIndex(i), f=s.frame, e=s.safeAreaInsets, d=s.deviceDescription.objectForKey("NSScreenNumber").unsignedIntValue; o.push({name:ObjC.unwrap(s.localizedName), w:f.size.width, h:f.size.height, scale:s.backingScaleFactor, top:e.top, visible:s.visibleFrame.size.height, builtin:$.CGDisplayIsBuiltin(d)});} JSON.stringify(o)'
launchctl asuser "$U" sudo -u "$N" osascript -l JavaScript -e "$JS" 2>&1 &
P=$!; ( sleep 20; kill $P 2>/dev/null ) & wait $P
echo "== crash reports"
ls -lt /Library/Logs/DiagnosticReports 2>/dev/null | head -20
for f in $(ls -t /Library/Logs/DiagnosticReports/WindowServer* 2>/dev/null | head -2); do echo "-- $f"; head -c 30000 "$f"; echo; done
echo "== WindowServer's log, 90 minutes"
log show --last 90m --style compact --predicate 'process == "WindowServer" AND (messageType == error OR messageType == fault OR eventMessage CONTAINS[c] "display" OR eventMessage CONTAINS[c] "iomfb" OR eventMessage CONTAINS[c] "hotplug")' 2>&1 | cut -c1-400 | awk '{k=$0; sub(/^[^ ]+ [^ ]+ /,"",k); if (c[k]++ < 5) print}' | head -4000
echo "== who knows the notch (the shared cache's strings)"
for f in /System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_arm64e*; do
  case $f in *.map|*.atlas|*.symbols) continue ;; esac
  perl -e '
    my ($f, $n) = ($ARGV[0], 0); $f =~ m{([^/]+)$}; my $b = $1; open F, "<:raw", $f or die "$f: $!"; my ($k, $o) = ("", 0);
    while (read F, my $d, 1 << 24) {
      my $s = $k . $d;
      while ($s =~ /partially-occluded|artwork-device|ArtworkDevice|[a-z_ ]notch|[a-z]Notch|kCGDisplay\w*Safe|safe_area|SafeAreaInset/g) {
        last if $n++ > 400; my $p = $-[0]; my $q = $p < 120 ? 0 : $p - 120; my $c = substr $s, $q, 320;
        $c =~ s/[^\x20-\x7e]+/|/g; printf "%s+%x: %s\n", $b, $o - length($k) + $p, $c; }
      $o += length $d; $k = substr $s, -400; $k = "" if length $s < 400; }' "$f"
done
echo "== end"
