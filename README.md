# macbookpro_lidclosed_autoeq

Automatically apply a **closed-lid EQ correction** to the MacBook Pro's built-in
speakers in clamshell mode, and bypass it completely when the lid is open — using
only free, open-source tools and native `launchd`.

Built for MacBook Pro models whose speakers sound muddy/occluded with the lid
closed and which lack Apple's built-in lid-closed speaker tuning.

## How it works

| Piece | What it does |
| :--- | :--- |
| [BlackHole 2ch](https://github.com/ExistentialAudio/BlackHole) | Virtual loopback audio driver (`brew install --cask blackhole-2ch`) |
| [SystemEQ for Mac](https://github.com/denzam/SystemEQ-for-Mac) (GPL-3.0) | Applies the closed-lid parametric EQ curve, then renders to the built-in speakers (`brew install --cask denzam/systemeq/systemeq`) |
| [switchaudio-osx](https://github.com/deweller/switchaudio-osx) (`SwitchAudioSource`) | CLI control of the macOS default output device (`brew install switchaudio-osx`) |
| `lid-audio-watcher` + `local.lid.audio` LaunchAgent | Event-driven watcher (`AppleClamshellState`, Core Audio output, SystemEQ lifecycle) that drives the chain — no polling |

**Closed lid** → SystemEQ for Mac runs with the closed-lid curve. In its
BlackHole backend mode the app makes `BlackHole 2ch` the default output and
renders `BlackHole 2ch → EQ → MacBook Pro Speakers`. macOS system audio is
therefore EQ'd only while the lid is closed.

**Open lid** → SystemEQ is quit; it hands the default output straight back to
the built-in speakers, so sound is untouched and has zero added latency.

**Other outputs** (AirPods, headphones, HDMI, USB DAC) are never redirected and
never EQ'd: if one is selected, the watcher leaves the chain off / quits SystemEQ.

```
lid closed:   macOS apps -> BlackHole 2ch -> SystemEQ (closed-lid curve) -> MacBook Pro Speakers
lid open:     macOS apps ---------------------------------------------> MacBook Pro Speakers
```

### Why the watcher drives SystemEQ instead of just calling `SwitchAudioSource`

The original [implementation plan](docs/implementation-plan.md) assumed
SystemEQ was a passive EQ that only processes audio explicitly routed into
BlackHole. In practice (SystemEQ for Mac 1.5.1):

* When EQ is enabled with the BlackHole backend, the app **itself** makes
  `BlackHole 2ch` the default output and restores the previous output when EQ
  is disabled or the app quits. Running `SwitchAudioSource -s "BlackHole 2ch"`
  externally is undone by the app immediately.
* On launch the app picks its physical output by an internal priority list and
  on a MacBook with an HDMI display attached it picked the display, not the
  speakers.

So the watcher controls the **app lifecycle** and steers the app's physical
output:

* **Lid closed:** launch SystemEQ (pre-seeded to auto-enable EQ). Once it has
  claimed `BlackHole 2ch`, run `SwitchAudioSource -s "MacBook Pro Speakers"` —
  the app reads the system output change, re-routes the EQ to the built-in
  speakers and re-claims `BlackHole 2ch`.
* **Lid open:** quit SystemEQ gracefully; if `BlackHole 2ch` is still the
  default output afterwards, switch back to the speakers explicitly.
* **External device chosen while closed (Bluetooth, headphones, HDMI, USB DAC):**
  the watcher quits SystemEQ immediately so it stops competing for the default
  output. SystemEQ restores the built-in speakers as it quits, so once it has
  exited the watcher switches straight back to the device you chose — the first
  selection sticks. The EQ chain stays off while that device is selected and
  re-arms automatically when you return to the built-in speakers or when the
  external device disconnects; opening the lid also resets it.
* **Freshly connected Bluetooth device:** if Bluetooth headphones/earbuds connect
  while the lid is closed and the current output is the BlackHole EQ chain or
  the built-in speakers, the watcher switches to them automatically (the same
  behaviour as a default Mac). Disconnecting them re-arms the closed-lid EQ.
* **Crash safety:** if SystemEQ disappears while `BlackHole 2ch` is the default
  output (which would be silent), the watcher switches back to the speakers
  within ~1 s and relaunches the app.
* **Volume:** SystemEQ's own BlackHole gain staging / volume handoff handles the
  normal path; the watcher's fallback `SwitchAudioSource` switch mirrors volume
  and mute onto the new output. Because SystemEQ resets BlackHole's virtual
  volume to 100% on launch, the watcher saves the user's listening level when
  leaving the chain (or from the speakers before a normal launch) and re-applies
  it to BlackHole before steering — so returning to the speakers keeps the
  previous volume instead of jumping to maximum.

## Closed-lid EQ curve (starting point)

10-band parametric, 48 kHz/44.1 kHz:

| Frequency | Gain | Purpose |
| :--- | :--- | :--- |
| 250 Hz | −3.5 dB | cut desk / hinge mud |
| 500 Hz | −3.0 dB | reduce boxiness |
| 4 kHz | +3.0 dB | restore vocal / presence clarity |
| 8 kHz | +4.0 dB | compensate high-frequency occlusion |
| 16 kHz | +3.5 dB | restore air |
| Preamp | −4.0 dB | headroom (auto-preamp / clipping protection) |

All other bands 0 dB. Tune to taste in SystemEQ's Equalizer tab; the values
live in `lid-audio-setup-eq.sh` for re-seeding.

## Install

Requirements: Apple Silicon or Intel MacBook with a lid, macOS 13+ (tested on
macOS 27.3, MacBook Pro M5 Pro, SystemEQ 1.5.1), [Homebrew](https://brew.sh),
and an admin password for the BlackHole driver install.

```bash
git clone https://github.com/bagnalln/macbookpro_lidclosed_autoeq.git
cd macbookpro_lidclosed_autoeq
./install.sh
```

`install.sh` will:

1. Install missing dependencies via Homebrew (`switchaudio-osx`,
   `denzam/systemeq/systemeq`, `blackhole-2ch`).
2. Copy the scripts into `~/bin/`.
3. Pre-seed SystemEQ for Mac's preferences (`com.denzam.SystemEQ`): closed-lid
   curve, BlackHole backend, EQ enabled at launch, welcome screen skipped.
4. Generate `~/Library/LaunchAgents/local.lid.audio.plist` with your home
   directory filled in and load `local.lid.audio`.

BlackHole's installer requires a reboot before the driver appears (if it is
already loaded, restarting Core Audio is enough). After installing, SystemEQ is
started automatically when needed; no GUI setup is required, though you can open
the app to double-check the curve.

### Files installed on the Mac

| Path | Purpose |
| :--- | :--- |
| `~/bin/lid-audio-watcher` | Watcher (event-driven: IOKit clamshell notifications, Core Audio output listeners, SystemEQ launch/terminate notifications — no polling) |
| `~/bin/lid-audio-setup-eq.sh` | Pre-seed / inspect SystemEQ preferences |
| `~/bin/lid-audio-install.sh` | Write the plist + load the LaunchAgent |
| `~/bin/lid-audio-verify.sh` | Verification summary |
| `~/bin/lid-audio-uninstall.sh` | Rollback |
| `~/Library/LaunchAgents/local.lid.audio.plist` | LaunchAgent (`KeepAlive`, `RunAtLoad`) |
| `~/Library/Logs/lid-audio.log` | Watcher log (changes and actions only) |
| `~/Library/Application Support/lid-audio/state` | Last observed state |

## Usage / verification

```bash
~/bin/lid-audio-watcher --status       # lid, default output, app, agent, recent log
~/bin/lid-audio-verify.sh         # full summary
~/bin/lid-audio-setup-eq.sh --show  # inspect seeded curve/settings
tail -f ~/Library/Logs/lid-audio.log
launchctl print gui/$(id -u)/local.lid.audio
```

Checklist (from the plan):

1. `SwitchAudioSource -a -t output` lists `MacBook Pro Speakers` and `BlackHole 2ch`.
2. With the lid closed, `lid-audio-watcher --status` shows default output
   `BlackHole 2ch`, SystemEQ running, `physical output kind: builtIn`, and a
   test sound plays through the speakers with the EQ applied.
3. `launchctl list | grep local.lid.audio` shows exit status `0`.
4. Close the lid (clamshell with power + external display): output becomes
   `BlackHole 2ch` within ~1–2 s; open it: output returns to
   `MacBook Pro Speakers` and SystemEQ quits.
5. Select headphones/Bluetooth/HDMI, close and open the lid: nothing is
   hijacked back to the built-in speakers and the closed-lid curve is not
   applied to the external device.

To exercise the open-lid branch without opening the lid (stop the agent first,
restart it afterwards with `~/bin/lid-audio-install.sh`):

```bash
launchctl bootout gui/$(id -u)/local.lid.audio
LID_AUDIO_TEST_LID=No ~/bin/lid-audio-watcher --once
```

## Optional: Native (Process Tap) backend

On macOS 14.4+ SystemEQ can capture system audio with a Process Tap instead of
BlackHole. The default output then stays on `MacBook Pro Speakers` the whole
time and the latency is lower; the watcher logic still works unchanged:

```bash
~/bin/lid-audio-setup-eq.sh --backend automatic   # or: native
```

macOS asks for "System Audio Recording" permission on the next launch. Revert
with `~/bin/lid-audio-setup-eq.sh --backend blackHole`.

## Known limitations

* Rerouting takes ~1–2 s after a lid change (SystemEQ startup + engine start).
* While the lid is closed and the chain is active, the macOS default output
  device is `BlackHole 2ch`, so volume keys act on that device (SystemEQ
  transfers volume to/from the speakers).
* If a non-managed external device is already selected when the lid closes, the
  chain stays off; audio on that device is direct and un-EQ'd by design.
* When you switch to a Bluetooth/external device while the lid is closed, the
  watcher briefly restores that device once SystemEQ has finished quitting, so
  the selection sticks on the first try.
* Auto-switch on connect applies to Bluetooth output devices (classic and LE)
  and only while the current output is the BlackHole EQ chain or the built-in
  speakers; it will not yank audio away from another external device you are
  already using.
* Verified on SystemEQ for Mac 1.5.1; a future version may rename its
  preferences or diagnostics events that the watcher and pre-seed helper read.

## Uninstall / rollback

```bash
~/bin/lid-audio-uninstall.sh             # removes agent, scripts, logs; restores speakers
~/bin/lid-audio-uninstall.sh --purge-eq  # also resets SystemEQ preferences
brew uninstall --cask blackhole-2ch systemeq   # optional: remove dependencies
brew uninstall switchaudio-osx
```

## Repository layout

```
bin/        scripts installed into ~/bin
launchd/    example of the generated LaunchAgent plist
docs/       original implementation plan
install.sh  one-shot installer for a fresh Mac
```

## License

Scripts in this repository are provided as-is under the MIT License (see
`LICENSE`). Third-party components keep their own licenses: SystemEQ for Mac
is GPL-3.0, switchaudio-osx is MIT, BlackHole is GPL-3.0.
