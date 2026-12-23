b64() { sips -Z 700 -s format jpeg -s formatOptions 45 "$1" --out /tmp/x.jpg >/dev/null; echo "IMG $(basename "$1") $(base64 -i /tmp/x.jpg | tr -d '\n')"; }
clang -framework AppKit click.m -o click; clang -fobjc-arc -framework AppKit mode.m -o mode; ./mode
defaults read com.apple.universalaccess reduceMotion; defaults write com.apple.universalaccess reduceMotion -bool false || sudo defaults write com.apple.universalaccess reduceMotion -bool false; killall Dock; sleep 2
open /Applications; sleep 2
/System/Applications/Mission\ Control.app/Contents/MacOS/Mission\ Control; sleep 2
./click .9743 .1333; sleep 2; ./click .9743 .1333; sleep 2; ./click .9743 .1333; sleep 1
screencapture -x shots/mc.png; b64 shots/mc.png
osascript -e 'tell application "System Events" to key code 53'; sleep 2
