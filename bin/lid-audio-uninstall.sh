#!/bin/bash
# lid-audio-uninstall.sh — rollback for the lid-state EQ switcher (plan section 6).
# Usage: lid-audio-uninstall.sh [--purge-eq]
#   --purge-eq  also delete the seeded SystemEQ preferences (resets the app)

set -u

LABEL="local.lid.audio"
UID_NUM="$(id -u)"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_NAME="SystemEQ for Mac"
DOMAIN="com.denzam.SystemEQ"

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
sleep 0.5
pkill -x "lid-audio-watcher" 2>/dev/null || true

if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    sleep 1
    pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    sleep 0.5
fi

# Put audio back on the built-in speakers if BlackHole was left as default.
SWITCH_AUDIO="$(command -v SwitchAudioSource || echo /opt/homebrew/bin/SwitchAudioSource)"
SPEAKERS="$("$SWITCH_AUDIO" -a -t output 2>/dev/null | grep -E '^MacBook (Pro|Air).*Speakers$' | head -n 1)"
if [ -n "$SPEAKERS" ] && [ "$("$SWITCH_AUDIO" -c -t output 2>/dev/null)" != "$SPEAKERS" ]; then
    "$SWITCH_AUDIO" -s "$SPEAKERS" -t output 2>/dev/null || true
fi

rm -f "$PLIST" \
      "$HOME/bin/lid-audio-watcher" \
      "$HOME/bin/lid-audio-watcher.swift" \
      "$HOME/bin/lid-audio.sh" \
      "$HOME/bin/lid-audio-setup-eq.sh" \
      "$HOME/bin/lid-audio-install.sh" \
      "$HOME/bin/lid-audio-verify.sh" \
      "$HOME/bin/lid-audio-uninstall.sh" \
      "$HOME/bin/LID-AUDIO-README.md" \
      "$HOME/Library/Logs/lid-audio.log" \
      "$HOME/Library/Logs/lid-audio.launchd.log"
rm -rf "$HOME/Library/Application Support/lid-audio"

if [ "${1:-}" = "--purge-eq" ]; then
    defaults delete "$DOMAIN" >/dev/null 2>&1 || true
    echo "Deleted SystemEQ preferences ($DOMAIN)."
fi

echo "Uninstalled local.lid.audio. Built-in speakers restored: ${SPEAKERS:-unknown}."
echo "Note: BlackHole 2ch (/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver) and"
echo "      SystemEQ for Mac (/Applications) were left installed; remove them with"
echo "      'brew uninstall --cask blackhole-2ch' and 'brew uninstall --cask systemeq'."
