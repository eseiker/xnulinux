# opens Mission Control and adds two desktops
b64() { sips -Z 700 -s format jpeg -s formatOptions 45 "$1" --out /tmp/x.jpg >/dev/null; echo "IMG $(basename "$1") $(base64 -i /tmp/x.jpg | tr -d '\n')"; }
/System/Applications/Mission\ Control.app/Contents/MacOS/Mission\ Control; sleep 3
screencapture -x shots/mc.png; b64 shots/mc.png
osascript <<'A'
on walk(e, d)
  tell application "System Events"
    set s to ""
    repeat with c in (UI elements of e)
      try
        set s to s & d & (role of c) & " / " & (description of c) & " / " & (name of c) & linefeed
      end try
      if (length of d) < 12 then set s to s & my walk(c, d & "  ")
    end repeat
  end tell
  return s
end walk
tell application "System Events" to set p to process "Dock"
return walk(p, "")
A
osascript <<'A'
tell application "System Events" to tell process "Dock"
  set g to group "Mission Control"
  repeat 2 times
    click button 1 of group "Spaces Bar" of UI element 1 of g
    delay 1
  end repeat
end tell
A
screencapture -x shots/mc2.png; b64 shots/mc2.png
osascript -e 'tell application "System Events" to key code 53'; sleep 2
defaults read com.apple.spaces | head -80
