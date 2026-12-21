#!/bin/bash
# install.sh — one-shot installer for the lid-closed EQ switcher.
#
# Usage: ./install.sh [--backend blackHole|automatic|native]
#
# Installs missing dependencies with Homebrew (if needed), copies the scripts
# and Swift watcher source to ~/bin, compiles the watcher with swiftc,
# pre-seeds SystemEQ for Mac with the closed-lid curve and loads the
# local.lid.audio LaunchAgent.
#
# BlackHole's installer needs sudo (you will be asked for your password in the
# terminal). The driver only registers after a reboot unless it was already
# loaded.

set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND="blackHole"
EQ_APP="/Applications/SystemEQ for Mac.app"
CLOSED_DEVICE="BlackHole 2ch"
UID_NUM="$(id -u)"

while [ $# -gt 0 ]; do
    case "$1" in
        --backend) BACKEND="${2:-}"; shift 2 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: this installer is for macOS only" >&2
    exit 1
fi

say() { printf '\n==> %s\n' "$*"; }

say "Checking Homebrew"
if ! command -v brew >/dev/null 2>&1; then
    echo "ERROR: Homebrew is required: https://brew.sh" >&2
    exit 1
fi

say "Installing switchaudio-osx (if missing)"
if ! command -v SwitchAudioSource >/dev/null 2>&1; then
    brew install switchaudio-osx
fi

say "Installing SystemEQ for Mac (if missing)"
if [ ! -d "$EQ_APP" ]; then
    brew trust denzam/systemeq 2>/dev/null || true
    brew install --cask denzam/systemeq/systemeq
fi

if [ "$BACKEND" = "blackHole" ]; then
    say "Checking BlackHole 2ch"
    if ! SwitchAudioSource -a -t output 2>/dev/null | grep -Fxq "$CLOSED_DEVICE"; then
        if [ -d /Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver ]; then
            echo "BlackHole driver is installed but not loaded yet — reboot (or restart Core Audio) before using the closed-lid chain."
        else
            brew install --cask blackhole-2ch
            echo "BlackHole installed — a full reboot is required before the device appears."
        fi
    fi
fi

say "Checking for the Swift compiler (Xcode Command Line Tools)"
if ! xcrun --find swiftc >/dev/null 2>&1; then
    echo "ERROR: swiftc not found. Install the Xcode Command Line Tools first: xcode-select --install" >&2
    exit 1
fi

say "Installing scripts and watcher source into ~/bin"
mkdir -p "$HOME/bin"
install -m 755 \
    "$REPO_DIR/bin/lid-audio-setup-eq.sh" \
    "$REPO_DIR/bin/lid-audio-install.sh" \
    "$REPO_DIR/bin/lid-audio-verify.sh" \
    "$REPO_DIR/bin/lid-audio-uninstall.sh" \
    "$HOME/bin/"
install -m 644 \
    "$REPO_DIR/src/LidAudioWatcher.swift" \
    "$HOME/bin/lid-audio-watcher.swift"

say "Pre-seeding SystemEQ for Mac (backend: $BACKEND)"
"$HOME/bin/lid-audio-setup-eq.sh" --backend "$BACKEND"

say "Compiling the Swift watcher and loading LaunchAgent local.lid.audio"
"$HOME/bin/lid-audio-install.sh"

say "Done"
echo "Status:"
"$HOME/bin/lid-audio-watcher" --status
echo
echo "If BlackHole was just installed, reboot once so the driver loads, then run:"
echo "  ~/bin/lid-audio-verify.sh"
