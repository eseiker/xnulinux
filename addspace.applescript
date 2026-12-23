tell application "System Events" to tell process "Dock"
  set out to ""
  repeat with e in (entire contents)
    try
      set out to out & (class of e as text) & " | " & (role of e) & " | " & (description of e) & " | " & (name of e) & linefeed
    end try
  end repeat
end tell
return out
