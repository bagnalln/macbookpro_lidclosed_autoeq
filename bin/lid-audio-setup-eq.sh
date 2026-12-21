#!/bin/bash
# lid-audio-setup-eq.sh — pre-seed SystemEQ for Mac for the closed-lid EQ chain
#
# Writes SystemEQ's own UserDefaults (bundle com.denzam.SystemEQ) so the GUI
# setup from Step 2 of the plan is done in advance:
#   * closed-lid 10-band curve (250 Hz -3.5, 500 Hz -3.0, 4 kHz +3.0,
#     8 kHz +4.0, 16 kHz +3.5 dB) with -4.0 dB auto-preamp
#   * audio backend: BlackHole (default) — or pass --backend automatic|native
#   * EQ enabled + "remember last state" on launch
#   * skip the first-run welcome/setup assistant
#
# SystemEQ must not be running while its defaults are written, so the script
# quits it first.
#
# Usage: lid-audio-setup-eq.sh [--backend blackHole|automatic|native] [--show]

set -euo pipefail

APP_NAME="SystemEQ for Mac"
DOMAIN="com.denzam.SystemEQ"
BACKEND="blackHole"

while [ $# -gt 0 ]; do
    case "$1" in
        --backend)
            BACKEND="${2:-}"
            shift 2
            ;;
        --show)
            echo "audioRoutingBackend = $(defaults read "$DOMAIN" audioRoutingBackend 2>/dev/null || echo '<unset>')"
            echo "eqStartupMode       = $(defaults read "$DOMAIN" eqStartupMode 2>/dev/null || echo '<unset>')"
            echo "eqWasEnabled        = $(defaults read "$DOMAIN" eqWasEnabled 2>/dev/null || echo '<unset>')"
            echo "hasCompletedSetup   = $(defaults read "$DOMAIN" hasCompletedSetup 2>/dev/null || echo '<unset>')"
            echo "--- lastPlayback.snapshot ---"
            defaults export "$DOMAIN" - 2>/dev/null | plutil -extract 'lastPlayback\.snapshot' raw -o - -- - 2>/dev/null | base64 -d 2>/dev/null || echo "<unset>"
            echo
            echo "--- lastPreset.snapshot ---"
            defaults export "$DOMAIN" - 2>/dev/null | plutil -extract 'lastPreset\.snapshot' raw -o - -- - 2>/dev/null | base64 -d 2>/dev/null || echo "<unset>"
            echo
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

case "$BACKEND" in
    blackHole|automatic|native) ;;
    *) echo "invalid --backend '$BACKEND' (expected blackHole, automatic or native)" >&2; exit 2 ;;
esac

# --- Closed-lid curve (10-band: 31.5, 63, 125, 250, 500, 1k, 2k, 4k, 8k, 16k) ---
# 250 Hz -3.5 dB | 500 Hz -3.0 dB | 4 kHz +3.0 dB | 8 kHz +4.0 dB | 16 kHz +3.5 dB
# Preamp -4.0 dB offsets the +4.0 dB peak boost (auto-preamp / clipping protection).
GAINS_JSON='[0,0,0,-3.5,-3,0,0,3,4,3.5]'
PREAMP='-4'
SNAPSHOT_JSON="{\"mode\":\"10-band\",\"gains\":${GAINS_JSON},\"preamp\":${PREAMP},\"bassBoost\":0}"

hex_of() { printf '%s' "$1" | od -An -tx1 | tr -d ' \n'; }
HEX="$(hex_of "$SNAPSHOT_JSON")"

# The app must not be running, or it would overwrite the keys on exit.
if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    echo "Quitting $APP_NAME so its preferences can be written..."
    osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 40); do
        pgrep -x "$APP_NAME" >/dev/null 2>&1 || break
        sleep 0.1
    done
    pkill -x "$APP_NAME" >/dev/null 2>&1 || true
    sleep 0.5
fi

defaults write "$DOMAIN" audioRoutingBackend -string "$BACKEND"
defaults write "$DOMAIN" eqStartupMode -string "restore_last_state"
defaults write "$DOMAIN" eqWasEnabled -bool true
defaults write "$DOMAIN" hasCompletedSetup -bool true
defaults write "$DOMAIN" lastPreset.snapshot -data "$HEX"
defaults write "$DOMAIN" lastPlayback.snapshot -data "$HEX"

echo "Seeded SystemEQ settings:"
echo "  audioRoutingBackend = $BACKEND"
echo "  eqStartupMode       = restore_last_state"
echo "  eqWasEnabled        = true"
echo "  hasCompletedSetup   = true"
echo "  EQ curve (10-band)  = ${GAINS_JSON}  preamp ${PREAMP} dB"
echo "  snapshot            = ${SNAPSHOT_JSON}"
