#!/bin/bash
# lid-audio-install.sh — install/refresh the local.lid.audio LaunchAgent.
# Assumes ~/bin/lid-audio.sh exists and lid-audio-setup-eq.sh has been run.

set -euo pipefail

LABEL="local.lid.audio"
SCRIPT="$HOME/bin/lid-audio.sh"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs"
UID_NUM="$(id -u)"

if [ ! -f "$SCRIPT" ]; then
    echo "ERROR: $SCRIPT not found" >&2
    exit 1
fi
chmod +x "$HOME/bin"/lid-audio*.sh
mkdir -p "$HOME/Library/LaunchAgents" "$LOG_DIR"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT}</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/lid-audio.launchd.log</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/lid-audio.launchd.log</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST"

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 1
launchctl bootstrap "gui/${UID_NUM}" "$PLIST"
launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 1

if launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1; then
    echo "LaunchAgent $LABEL loaded (pid $(launchctl print "gui/${UID_NUM}/${LABEL}" | awk '/^\tpid = / {print $3; exit}'))"
else
    echo "ERROR: LaunchAgent $LABEL did not load" >&2
    exit 1
fi
