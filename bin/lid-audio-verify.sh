#!/bin/bash
# lid-audio-verify.sh — verification summary for the lid-state EQ switcher (plan section 5).

set -u
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

WATCHER="$HOME/bin/lid-audio-watcher"

echo "===== 1. Output devices ====="
SwitchAudioSource -a -t output
echo "(default: $(SwitchAudioSource -c -t output 2>/dev/null || echo unknown))"

if [ ! -x "$WATCHER" ]; then
    echo
    echo "ERROR: $WATCHER is not installed (run ./install.sh from the repository)" >&2
    exit 1
fi

echo
echo "===== 2. Lid / EQ app / agent status ====="
"$WATCHER" --status

echo
echo "===== 3. launchd last exit status ====="
launchctl list 2>/dev/null | awk '$3 == "local.lid.audio" {print "label="$3" pid="$1" last_exit="$2}' || true

echo
echo "===== 4. Live lid test ====="
LID="$(ioreg -r -k AppleClamshellState -d 4 2>/dev/null | awk -F'= ' '/"AppleClamshellState"/ {print $2; exit}' | tr -d '[:space:]')"
CUR="$(SwitchAudioSource -c -t output 2>/dev/null)"
APP="no"; pgrep -x "SystemEQ for Mac" >/dev/null 2>&1 && APP="yes"
echo "lid=$LID  default_output=\"$CUR\"  systemeq_running=$APP"
if [ "$LID" = "Yes" ]; then
    [ "$CUR" = "BlackHole 2ch" ] && echo "PASS: lid closed and output is BlackHole 2ch (EQ chain active)" \
                                  || echo "NOTE: lid closed but output is \"$CUR\" (see log above; expected BlackHole 2ch)"
else
    [ "$CUR" != "BlackHole 2ch" ] && echo "PASS: lid open and output is not BlackHole ($CUR)" \
                                  || echo "FAIL: lid open but output is still BlackHole 2ch"
fi
