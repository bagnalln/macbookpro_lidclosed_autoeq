#!/bin/bash
# lid-audio-install.sh — compile the Swift watcher (if its source is present)
# and install/refresh the local.lid.audio LaunchAgent.

set -euo pipefail

LABEL="local.lid.audio"
BIN="$HOME/bin/lid-audio-watcher"
SRC="${LID_AUDIO_SWIFT_SRC:-$HOME/bin/lid-audio-watcher.swift}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs"
UID_NUM="$(id -u)"

mkdir -p "$HOME/Library/LaunchAgents" "$LOG_DIR"
chmod +x "$HOME/bin"/lid-audio*.sh 2>/dev/null || true

# --- Stop any running watcher (old bash watcher or previous binary) ---
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 1
pkill -x "lid-audio-watcher" 2>/dev/null || true

# --- Build the Swift watcher ---
if [ -f "$SRC" ]; then
    if ! xcrun --find swiftc >/dev/null 2>&1; then
        echo "ERROR: swiftc not found. Install the Xcode Command Line Tools: xcode-select --install" >&2
        exit 1
    fi
    TMP_BIN="$(mktemp "${TMPDIR:-/tmp}/lid-audio-watcher.XXXXXX")"
    echo "Compiling $(basename "$SRC")..."
    # Use xcrun so the SDK / toolchain environment is set up correctly.
    xcrun swiftc -O -swift-version 5 -o "$TMP_BIN" "$SRC"
    install -m 755 "$TMP_BIN" "$BIN"
    rm -f "$TMP_BIN"
elif [ ! -x "$BIN" ]; then
    echo "ERROR: neither $SRC nor a compiled $BIN was found" >&2
    exit 1
fi

# --- LaunchAgent ---
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${BIN}</string>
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

launchctl bootstrap "gui/${UID_NUM}" "$PLIST"
launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 1

if launchctl print "gui/${UID_NUM}/${LABEL}" >/dev/null 2>&1; then
    echo "LaunchAgent $LABEL loaded (pid $(launchctl print "gui/${UID_NUM}/${LABEL}" | awk '/^\tpid = / {print $3; exit}'))"
else
    echo "ERROR: LaunchAgent $LABEL did not load" >&2
    exit 1
fi

# Remove the legacy polling watcher from previous installs.
if [ -f "$HOME/bin/lid-audio.sh" ]; then
    rm -f "$HOME/bin/lid-audio.sh"
    echo "Removed legacy ~/bin/lid-audio.sh"
fi
