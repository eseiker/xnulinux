#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# In the hosted macOS, as root (pointer.py sends it there): where macOS has the pointer, each place it comes to in 16 seconds.
U=$(stat -f %u /dev/console); N=$(id -un "$U")
JS='ObjC.import("AppKit"); var s=$.NSScreen.screens.objectAtIndex(0), f=s.frame, o=[["screen", f.size.width, f.size.height, s.backingScaleFactor, s.safeAreaInsets.top]], last="", end=Date.now()+16000; while (Date.now()<end) { var p=$.NSEvent.mouseLocation, k=[p.x, f.size.height-p.y]; if (String(k)!=last) { last=String(k); o.push(k); } delay(0.02); } JSON.stringify(o)'
launchctl asuser "$U" sudo -u "$N" osascript -l JavaScript -e "$JS" 2>&1
