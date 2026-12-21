#!/bin/bash
# lid-audio.sh — lid-state audio EQ switcher for macOS
#
# Lid closed  -> make sure SystemEQ for Mac is running with the closed-lid EQ
#                curve. SystemEQ (BlackHole backend) becomes the default output
#                ("BlackHole 2ch") and plays the EQ'd signal to the built-in
#                speakers itself. Because the app's own automatic physical-output
#                choice can land on an external device (e.g. an HDMI display),
#                the watcher steers it to the built-in speakers right after it
#                claims BlackHole.
# Lid open    -> quit SystemEQ (it hands the default output back to the
#                built-in speakers); if "BlackHole 2ch" is still the default
#                output afterwards, switch back to the speakers explicitly.
# Other output (AirPods, headphones, HDMI, DAC) -> never redirected; SystemEQ
#                is kept off / quit so the closed-lid curve is not applied to
#                those devices.
#
# Usage:
#   lid-audio.sh            persistent watcher loop (what launchd runs)
#   lid-audio.sh --once     evaluate the current state once and exit
#   lid-audio.sh --status   print diagnostics and exit

set -u

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
EQ_APP_NAME="SystemEQ for Mac"
EQ_BUNDLE_ID="com.denzam.SystemEQ"
CLOSED_DEVICE="BlackHole 2ch"
# Empty = auto-detect the built-in speakers (e.g. "MacBook Pro Speakers").
OPEN_DEVICE="${OPEN_DEVICE:-}"
POLL_INTERVAL="${POLL_INTERVAL:-1}"

STATE_DIR="$HOME/Library/Application Support/lid-audio"
STATE_FILE="$STATE_DIR/state"
LOG_FILE="$HOME/Library/Logs/lid-audio.log"
LOG_MAX_BYTES=262144
LAUNCH_AGENT_LABEL="local.lid.audio"
LAUNCH_AGENT_PLIST="$HOME/Library/LaunchAgents/$LAUNCH_AGENT_LABEL.plist"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")"

log() {
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') [$$] $*"
    if [ -f "$LOG_FILE" ]; then
        local size
        size=$(wc -c < "$LOG_FILE" 2>/dev/null | tr -d ' ')
        if [ "${size:-0}" -gt "$LOG_MAX_BYTES" ]; then
            tail -c $((LOG_MAX_BYTES / 2)) "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null \
                && mv "$LOG_FILE.tmp" "$LOG_FILE"
        fi
    fi
    printf '%s\n' "$line" >> "$LOG_FILE"
}

# ioreg prints:  "AppleClamshellState" = Yes     (or No, or nothing on desktops)
# LID_AUDIO_TEST_LID=Yes|No overrides the reading (testing only).
lid_state() {
    if [ -n "${LID_AUDIO_TEST_LID:-}" ]; then
        printf '%s' "$LID_AUDIO_TEST_LID"
        return 0
    fi
    ioreg -r -k AppleClamshellState -d 4 2>/dev/null \
        | awk -F'= ' '/"AppleClamshellState"/ {print $2; exit}' \
        | tr -d '[:space:]'
}

all_outputs() {
    SwitchAudioSource -a -t output 2>/dev/null
}

current_output() {
    SwitchAudioSource -c -t output 2>/dev/null
}

detect_open_device() {
    local name
    name="$(all_outputs | grep -E '^(MacBook (Pro|Air)|iMac|Mac mini|Mac Studio|Mac Pro).*Speakers$' | head -n 1)"
    if [ -z "$name" ]; then
        name="$(all_outputs | grep -E '^(Built-in Output|Internal Speakers)$' | head -n 1)"
    fi
    printf '%s' "$name"
}

app_running() {
    pgrep -x "$EQ_APP_NAME" >/dev/null 2>&1
}

device_present() {
    all_outputs | grep -Fxq "$1"
}

switch_output() {
    local target="$1" why="$2" volume_src=""
    # Capture the level of the device we are leaving before the switch, because
    # `get volume settings` reports the current default output.
    volume_src="$(osascript -e 'get volume settings' 2>/dev/null || true)"
    if SwitchAudioSource -s "$target" -t output >/dev/null 2>&1; then
        log "switched output -> \"$target\" ($why)"
        if [ -n "$volume_src" ]; then
            local vol muted
            vol="$(printf '%s' "$volume_src" | sed -n 's/.*output volume:\([0-9]*\).*/\1/p')"
            muted="$(printf '%s' "$volume_src" | sed -n 's/.*output muted:\(true\|false\).*/\1/p')"
            if [ -n "$vol" ]; then
                osascript -e "set volume output volume $vol output muted ${muted:-false}" >/dev/null 2>&1 || true
            fi
        fi
    else
        log "ERROR: failed to switch output to \"$target\""
        return 1
    fi
}

launch_eq_app() {
    # Guarantee the app auto-enables EQ when it starts.
    defaults write "$EQ_BUNDLE_ID" eqWasEnabled -bool true >/dev/null 2>&1 || true
    if open -g -a "$EQ_APP_NAME" >/dev/null 2>&1; then
        log "launched $EQ_APP_NAME"
        return 0
    fi
    log "ERROR: failed to launch $EQ_APP_NAME"
    return 1
}

quit_eq_app() {
    local why="$1" i=0
    osascript -e "tell application \"$EQ_APP_NAME\" to quit" >/dev/null 2>&1 &
    while [ "$i" -lt 40 ]; do
        app_running || { log "quit $EQ_APP_NAME ($why)"; return 0; }
        sleep 0.1
        i=$((i + 1))
    done
    # Graceful quit did not finish (e.g. a modal dialog is open): terminate.
    pkill -x "$EQ_APP_NAME" >/dev/null 2>&1 || true
    sleep 0.5
    if app_running; then
        log "WARNING: could not quit $EQ_APP_NAME ($why)"
        return 1
    fi
    log "terminated $EQ_APP_NAME ($why)"
    return 0
}

# Parse the physical output SystemEQ is currently rendering to ("builtIn",
# "externalAudio", "usbAudio", "blackHole"), from the app's own diagnostics log.
eq_app_output_kind() {
    local diag="$HOME/Library/Application Support/SystemEQ for Mac/diagnostics-session.json"
    [ -f "$diag" ] || { printf ''; return 0; }
    osascript -l JavaScript -e '
        ObjC.import("Foundation");
        function run(argv) {
            try {
                var s = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
                if (!s || s.isNil()) return "";
                var d = JSON.parse(ObjC.unwrap(s));
                var last = "";
                var sessions = d.sessions || [];
                for (var i = 0; i < sessions.length; i++) {
                    var evs = sessions[i].events || [];
                    for (var j = 0; j < evs.length; j++) {
                        var e = evs[j];
                        if (e.name === "routing.enable.succeeded" && e.details && e.details.outputKind) last = e.details.outputKind;
                        if (e.name === "routing.disable.request") last = "";
                    }
                }
                return last;
            } catch (err) { return ""; }
        }' "$diag" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Core decision logic (runs once per tick)
# ---------------------------------------------------------------------------
LAST_LAUNCH_EPOCH=0
STEERED_PID=""
STEER_EPOCH=0

launch_if_allowed() {
    local now
    if ! device_present "$CLOSED_DEVICE"; then
        log "WARNING: \"$CLOSED_DEVICE\" is not available (driver not loaded); leaving output on \"$OPEN_DEVICE\""
        return 0
    fi
    now=$(date +%s)
    if [ $((now - LAST_LAUNCH_EPOCH)) -lt 5 ]; then
        return 0   # back off if the app is crash-looping
    fi
    LAST_LAUNCH_EPOCH=$now
    launch_eq_app
}

evaluate_once() {
    local lid out running now pid kind

    if [ -z "$OPEN_DEVICE" ]; then
        OPEN_DEVICE="$(detect_open_device)"
    fi
    if [ -z "$OPEN_DEVICE" ]; then
        log "ERROR: could not detect built-in speakers; is switchaudio-osx installed?"
        return 1
    fi

    lid="$(lid_state)"
    if [ -z "$lid" ]; then
        return 0   # clamshell state not readable (desktop Mac or transient error)
    fi

    out="$(current_output)"
    [ -z "$out" ] && return 0

    running=0
    app_running && running=1

    # Log/record only when the observed situation changes.
    local snap="$lid|$out|$running"
    local last=""
    [ -f "$STATE_FILE" ] && last="$(cat "$STATE_FILE" 2>/dev/null || true)"
    if [ "$snap" != "$last" ]; then
        log "state: lid=$lid output=\"$out\" eq_app=$running"
        printf '%s' "$snap" > "$STATE_FILE"
    fi

    if [ "$lid" = "Yes" ]; then
        case "$out" in
            "$CLOSED_DEVICE")
                if [ "$running" -eq 0 ]; then
                    # EQ app died while BlackHole was still the default output:
                    # audio would be silent, so put the speakers back first.
                    switch_output "$OPEN_DEVICE" "lid closed but EQ app was not running"
                    STEERED_PID=""
                    launch_if_allowed
                else
                    pid="$(pgrep -x "$EQ_APP_NAME" | head -n 1)"
                    now=$(date +%s)
                    if [ "$pid" != "$STEERED_PID" ]; then
                        # The app has just claimed BlackHole. Its own default
                        # choice of physical output can be an external device
                        # (e.g. an HDMI display), so steer it to the speakers.
                        switch_output "$OPEN_DEVICE" "point EQ output at built-in speakers"
                        STEERED_PID="$pid"
                        STEER_EPOCH=$now
                    elif [ $((now - STEER_EPOCH)) -ge 2 ]; then
                        kind="$(eq_app_output_kind)"
                        if [ "$kind" = "externalAudio" ] || [ "$kind" = "usbAudio" ]; then
                            # The user picked another device (AirPods, headphones,
                            # HDMI, DAC) while the lid is closed. Quit SystemEQ:
                            # it hands that device back as the default output.
                            quit_eq_app "external device selected while lid is closed (output kind: $kind)"
                            STEERED_PID=""
                        fi
                    fi
                fi
                ;;
            "$OPEN_DEVICE")
                if [ "$running" -eq 0 ]; then
                    STEERED_PID=""
                    launch_if_allowed
                fi
                # App running but not yet on BlackHole = still starting up.
                ;;
            *)
                # External device in use (AirPods, headphones, HDMI, DAC) while
                # the lid is closed: do not redirect it and do not apply EQ to it.
                if [ "$running" -eq 1 ]; then
                    quit_eq_app "external output \"$out\" in use while lid is closed"
                    STEERED_PID=""
                fi
                ;;
        esac
    else
        # Lid open (or state flipped back): bypass the EQ chain.
        if [ "$running" -eq 1 ]; then
            quit_eq_app "lid opened"
            STEERED_PID=""
            out="$(current_output)"
        fi
        if [ "$out" = "$CLOSED_DEVICE" ]; then
            switch_output "$OPEN_DEVICE" "lid open; \"$CLOSED_DEVICE\" was still the default output"
        fi
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Modes
# ---------------------------------------------------------------------------
print_status() {
    local uid lid out cur running
    uid="$(id -u)"
    lid="$(lid_state)"
    cur="$(current_output)"
    running="no"
    app_running && running="yes"
    [ -z "$OPEN_DEVICE" ] && OPEN_DEVICE="$(detect_open_device)"
    printf '%-31s : %s\n' "Built-in speakers (open device)" "${OPEN_DEVICE:-<not found>}"
    printf '%-31s : %s\n' "Closed-lid device" "$CLOSED_DEVICE"
    printf '%-31s : %s\n' "Lid state (AppleClamshellState)" "${lid:-<unreadable>}"
    printf '%-31s : %s\n' "Current default output" "${cur:-<unknown>}"
    printf '%-31s : %s\n' "$EQ_APP_NAME running" "$running"
    if [ "$running" = "yes" ]; then
        printf '%-31s : %s\n' "SystemEQ physical output kind" "$(eq_app_output_kind)"
    fi
    echo "Output devices                  :"
    all_outputs | sed 's/^/    /'
    echo "SystemEQ settings:"
    for key in audioRoutingBackend eqWasEnabled eqStartupMode hasCompletedSetup; do
        printf '    %-22s = %s\n' "$key" "$(defaults read "$EQ_BUNDLE_ID" "$key" 2>/dev/null || echo '<unset>')"
    done
    if launchctl print "gui/$uid/$LAUNCH_AGENT_LABEL" >/dev/null 2>&1; then
        echo "LaunchAgent                     : loaded ($LAUNCH_AGENT_LABEL, pid $(launchctl print "gui/$uid/$LAUNCH_AGENT_LABEL" 2>/dev/null | awk '/^\tpid = / {print $3; exit}'))"
    else
        echo "LaunchAgent                     : NOT loaded ($LAUNCH_AGENT_LABEL)"
    fi
    echo "Last recorded state             : $(cat "$STATE_FILE" 2>/dev/null || echo '<none>')"
    if [ -f "$LOG_FILE" ]; then
        echo "Recent log ($LOG_FILE):"
        tail -n 12 "$LOG_FILE" | sed 's/^/    /'
    fi
}

case "${1:-}" in
    --once)
        evaluate_once
        ;;
    --status)
        print_status
        ;;
    ""|--daemon)
        log "watcher started (poll ${POLL_INTERVAL}s)"
        trap 'log "watcher stopping"; exit 0' TERM INT
        while true; do
            evaluate_once
            sleep "$POLL_INTERVAL" &
            wait $! 2>/dev/null || true
        done
        ;;
    *)
        echo "usage: $(basename "$0") [--once|--status]" >&2
        exit 2
        ;;
esac
