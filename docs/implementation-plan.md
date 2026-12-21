# Implementation Plan: Automated Lid-State EQ Switching on macOS (100% Free & Open Source)

## 1. Objective

Automatically apply a **lid-closed EQ profile** to the MacBook's built-in speakers when the lid is closed (clamshell mode) and revert to a **normal/flat profile** when the lid is open—using only free, open-source (FOSS) tools and native macOS scheduling (`launchd`).

---

## 2. Architecture & Chosen Stack

Because most macOS GUI EQ apps lack a public CLI/AppleScript preset-switching API, this design decouples **lid detection**, **audio routing**, and **DSP equalization**:

| Component | Tool / Source | Role |
| :--- | :--- | :--- |
| **Virtual Audio Driver** | `blackhole-2ch` (Homebrew cask) | Provides a virtual output sink (`BlackHole 2ch`) that routes system audio into the closed-lid EQ chain. |
| **System-Wide EQ (FOSS)** | **SystemEQ for Mac** (`denzam/SystemEQ-for-Mac`) or **Equaliser** (`cvknage/equaliser`) | Reads from `BlackHole 2ch`, applies the lid-closed parametric EQ curve, and outputs to the built-in speakers. |
| **CLI Output Switcher** | `switchaudio-osx` (`SwitchAudioSource`, MIT license via Homebrew) | Switches the macOS default output device between Built-in Speakers (open) and `BlackHole 2ch` (closed). |
| **Lid-State Watcher** | Bash script + `launchd` `LaunchAgent` | Polls `ioreg` for `AppleClamshellState` every 2 seconds and invokes `SwitchAudioSource` only on state change. |

### Why Routing-Based Switching Works Best

* **Lid Open:** macOS outputs directly to `"MacBook Pro Speakers"` / `"MacBook Air Speakers"` (zero extra latency, bypassed EQ, untouched normal sound).
* **Lid Closed:** `SwitchAudioSource` routes macOS output to `"BlackHole 2ch"`, which feeds the FOSS EQ app configured with the lid-closed compensation preset and forwarded to the built-in speakers.

---

## 3. Prerequisites & Environment Discovery

The executing agent should verify/collect the following on the target Mac before making changes:

1. Check macOS version (`sw_vers`) and architecture (`uname -m`).
2. Confirm Homebrew is installed (`which brew`).
3. List exact built-in speaker device name after installing `switchaudio-osx` (`SwitchAudioSource -a -t output`).

---

## 4. Step-by-Step Implementation

### Step 1: Install FOSS Dependencies

Run via Homebrew:

```bash
brew install switchaudio-osx
brew install --cask blackhole-2ch
```

> **Required Reboot:** `blackhole-2ch` installs a Core Audio HAL plug-in in `/Library/Audio/Plug-Ins/HAL` and **requires a full system reboot** before macOS registers the device. Pause and instruct the user to reboot before proceeding to Step 2.

### Step 2: Configure the Closed-Lid EQ Chain (One-Time GUI Setup)

1. Install **SystemEQ for Mac** (or **Equaliser** on Apple Silicon / macOS 15+).
   * For **SystemEQ for Mac**: Open **Audio Routing → Audio Engine**, select **BlackHole** as the backend (instead of Process Tap) so EQ only processes audio routed through `BlackHole 2ch`.
   * Set the app's physical output destination to the MacBook's built-in speakers.
2. Create and enable a **Closed Lid** EQ preset as a starting baseline:
   * **250 Hz:** `-3.5 dB` (cut desk/hinge mud)
   * **500 Hz:** `-3.0 dB` (reduce boxiness)
   * **4 kHz:** `+3.0 dB` (restore vocal/presence clarity)
   * **8 kHz:** `+4.0 dB` (compensate for high-frequency occlusion)
   * **16 kHz:** `+3.5 dB` (restore air)
   * Enable **Auto-Preamp / Clipping Protection**.
3. Enable **Launch at Login** in SystemEQ settings so the EQ engine stays ready in the menu bar.
4. Set a comfortable initial system volume for `BlackHole 2ch` (macOS stores separate volume levels per output device).

### Step 3: Create the Lid-State Switcher Script

Create `~/bin/lid-audio.sh` and substitute `<BUILTIN_SPEAKERS>` with the exact output name from `SwitchAudioSource -a -t output`:

```bash
mkdir -p "$HOME/bin"
cat <<'EOF' > "$HOME/bin/lid-audio.sh"
#!/bin/bash
set -euo pipefail

# Ensure Homebrew binaries are available under launchd
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

OPEN_DEVICE="<BUILTIN_SPEAKERS>"
CLOSED_DEVICE="BlackHole 2ch"
STATE_FILE="${TMPDIR:-/tmp}/lid_eq_state"

LAST_STATE="$(cat "$STATE_FILE" 2>/dev/null || true)"
LID_STATE="$(ioreg -r -k AppleClamshellState -d 4 \
  | awk -F'= ' '/"AppleClamshellState"/ {print $2; exit}')"

# Exit silently if state is unreadable or unchanged
[ -z "${LID_STATE:-}" ] && exit 0
[ "$LID_STATE" = "$LAST_STATE" ] && exit 0

CURRENT_OUT="$(SwitchAudioSource -c -t output 2>/dev/null || true)"

# Only auto-switch if the user is currently on one of the two managed devices
# (Prevents overriding AirPods, HDMI, or external DACs when connected)
if [ "$CURRENT_OUT" != "$OPEN_DEVICE" ] && [ "$CURRENT_OUT" != "$CLOSED_DEVICE" ]; then
  printf '%s' "$LID_STATE" > "$STATE_FILE"
  exit 0
fi

if [ "$LID_STATE" = "Yes" ]; then
  SwitchAudioSource -s "$CLOSED_DEVICE" -t output
else
  SwitchAudioSource -s "$OPEN_DEVICE" -t output
fi

printf '%s' "$LID_STATE" > "$STATE_FILE"
EOF
chmod +x "$HOME/bin/lid-audio.sh"
```

### Step 4: Register the `launchd` Agent

Create `~/Library/LaunchAgents/local.lid.audio.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>local.lid.audio</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-lc</string>
    <string>$HOME/bin/lid-audio.sh</string>
  </array>
  <key>StartInterval</key>
  <integer>2</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>/tmp/lid-audio.out.log</string>
  <key>StandardErrorPath</key>
  <string>/tmp/lid-audio.err.log</string>
</dict>
</plist>
```

Load and start the agent:

```bash
launchctl bootout "gui/$(id -u)/local.lid.audio" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.lid.audio.plist"
```

---

## 5. Verification Plan

1. **Device check:** Run `SwitchAudioSource -a -t output` and confirm both the built-in speakers and `BlackHole 2ch` appear.
2. **Manual switch check:** Run `SwitchAudioSource -s "BlackHole 2ch" -t output` while playing audio. Confirm audio plays through the built-in speakers with the closed-lid EQ applied, then switch back to `<BUILTIN_SPEAKERS>`.
3. **Daemon check:** Run `launchctl list | grep local.lid.audio` and confirm exit status `0`.
4. **Live lid test:** With the Mac docked in clamshell mode (power + external display connected), close the lid for 3–5 seconds and run `SwitchAudioSource -c -t output` (expect `BlackHole 2ch`). Open the lid and verify it reverts to `<BUILTIN_SPEAKERS>`.
5. **External device safety check:** Switch output to headphones/Bluetooth, close and open the lid, and verify the script does **not** hijack audio back to the built-in speakers.

---

## 6. Known Limitations & Rollback

* **Volume sync:** Because macOS maintains separate volume states for `BlackHole 2ch` and built-in speakers, volume adjustments on one path won't automatically mirror the other.
* **Rollback / Uninstall:**

  ```bash
  launchctl bootout "gui/$(id -u)/local.lid.audio"
  rm -f "$HOME/Library/LaunchAgents/local.lid.audio.plist" "$HOME/bin/lid-audio.sh" "${TMPDIR:-/tmp}/lid_eq_state"
  SwitchAudioSource -s "<BUILTIN_SPEAKERS>" -t output
  ```