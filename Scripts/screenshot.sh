#!/usr/bin/env bash
# Launches the bundled app and captures its main window to a PNG, so an
# agent (or you) can actually look at the UI.
#
# Requires Screen Recording permission for whichever terminal runs it:
#   System Settings > Privacy & Security > Screen & System Audio Recording
#
# Usage: APP_NAME=MDViewer Scripts/screenshot.sh [output.png]
set -euo pipefail

: "${APP_NAME:?}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/$APP_NAME.app"
OUT="${1:-$ROOT/build/screenshot.png}"

[[ -d "$APP" ]] || { echo "error: $APP not found — run 'make bundle' first" >&2; exit 1; }

# Relaunch fresh so the screenshot reflects the current build.
if pkill -f "$APP/Contents/MacOS/$APP_NAME" 2>/dev/null; then
    # Launch Services needs a moment to forget a just-killed process, or the
    # relaunch fails with -609.
    for _ in $(seq 1 20); do
        pgrep -f "$APP/Contents/MacOS/$APP_NAME" >/dev/null || break
        sleep 0.1
    done
    sleep 0.4
fi
open -a "$APP"

# Wait for a real window to appear.
PID=""
WINDOW_ID=""
for _ in $(seq 1 40); do
    sleep 0.25
    PID="$(pgrep -f "$APP/Contents/MacOS/$APP_NAME" | head -1 || true)"
    [[ -n "$PID" ]] || continue
    WINDOW_ID="$(swift "$ROOT/Scripts/window-id.swift" "$PID" 2>/dev/null || true)"
    [[ -n "$WINDOW_ID" ]] && break
done

if [[ -z "$WINDOW_ID" ]]; then
    echo "error: no window appeared for $APP_NAME within 10s" >&2
    exit 1
fi

mkdir -p "$(dirname "$OUT")"
# -x silences the shutter, -o drops the window shadow.
if ! screencapture -x -o -l"$WINDOW_ID" "$OUT" 2>/tmp/screencapture.err; then
    cat /tmp/screencapture.err >&2
    cat >&2 <<'MSG'

The app launched fine, but this terminal lacks Screen Recording permission,
so macOS refused the capture. Grant it once:

  System Settings > Privacy & Security > Screen & System Audio Recording
    -> enable your terminal (Terminal, iTerm, Ghostty, VS Code, ...)

Then fully quit and reopen the terminal and re-run `make shot`. Open the
pane directly with:

  open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

MSG
    exit 1
fi
echo "Captured $OUT"
