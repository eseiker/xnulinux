#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the hosted macOS, as root, beside a built xnu-spaces (build-darwin.sh): install it and start it in the session of the
# user at the screen, now and at each login. macOS then asks that user whether it may control the computer (System
# Settings, Privacy & Security, Accessibility), and asks again after a new build. `install.sh remove` takes it away.
set -euo pipefail
cd "$(dirname "$0")"
L=org.xnulinux.spaces; P=/Library/LaunchAgents/$L.plist; B=/usr/local/libexec/xnu-spaces
[ "$(id -u)" = 0 ] || { echo "as root: sudo bash $0" >&2; exit 1; }
U=$(stat -f %u /dev/console)
[ "$U" != 0 ] || { echo "nobody is logged in at the screen" >&2; exit 1; }
if launchctl print "gui/$U/$L" > /dev/null 2>&1; then launchctl bootout "gui/$U/$L"; fi
if [ "${1:-}" = remove ]; then rm -f "$P" "$B"; echo "xnu-spaces: removed"; exit; fi
[ -x xnu-spaces ] || { echo "no xnu-spaces here: build-darwin.sh first" >&2; exit 1; }
install -d -m 755 "$(dirname "$B")"
install -m 755 xnu-spaces "$B"
cat > "$P" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>$L</string>
	<key>ProgramArguments</key><array><string>$B</string></array>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ProcessType</key><string>Interactive</string>
	<key>StandardErrorPath</key><string>/tmp/xnu-spaces.log</string>
</dict></plist>
PLIST
chown root:wheel "$P"; chmod 644 "$P"
launchctl bootstrap "gui/$U" "$P"
echo "xnu-spaces: running for user $U (its messages: /tmp/xnu-spaces.log)"
