#!/usr/bin/env bash
# run.sh — build chord release, kill any running instance, launch.
#
# Matches wand / facet's developer-loop convention so the agent
# can iterate without asking the user to relaunch by hand.
#
#   ./run.sh          run .build/release/chord in the foreground
#   ./run.sh --app    package Chord.app again and open it

set -euo pipefail

cd "$(dirname "$0")"

LOG=/tmp/chord-run.log

# Package on every --app run: a Chord.app left by an earlier run holds
# that run's binary, not the one built from the current source.
# package.sh does the release build itself.
if [[ "${1:-}" == "--app" ]]; then
  ./package.sh
else
  echo "→ swift build -c release"
  swift build -c release
fi

echo "→ killing existing chord instances"
pkill -f "chord(\.app)?/Contents/MacOS/chord" 2>/dev/null || true
pkill -x "chord" 2>/dev/null || true
sleep 0.2

if [[ "${1:-}" == "--app" ]]; then
  echo "→ open Chord.app (CHORD_DEBUG=1)"
  open Chord.app --env CHORD_DEBUG=1
else
  echo "→ launching CHORD_DEBUG=1 .build/release/chord (foreground, logging to $LOG)"
  CHORD_DEBUG=1 .build/release/chord 2>&1 | tee "$LOG"
fi
