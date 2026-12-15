#!/usr/bin/env bash
# Builds the app, stops every running Tideline (the app and any daemon, including ones a crashed
# or force-quit app left behind), then opens the new build. Usage: app/reload.sh [--debug]
#
# It builds first, so a failed build leaves the running app alone. Every daemon has to go, not just
# the app's: the new app connects to whatever daemon owns the socket, and an old one would keep
# running the old daemon and currents.
set -euo pipefail
cd "$(dirname "$0")"

./build.sh "$@"
APP="$(pwd)/build/Tideline.app"

# Matches the app binary in any Tideline.app, and daemons run by the app or from a terminal.
APP_PATTERN='Tideline\.app/Contents/MacOS/Tideline( |$)'
DAEMON_PATTERN='daemon/cli\.ts daemon( |$)'
# Currents run as deno subprocesses of a daemon; the daemon stops them, but check anyway.
CURRENT_PATTERN='Tideline\.app/Contents/Resources/tideline/'

# SIGTERM, then SIGKILL whatever is still there after a few seconds.
stop() {
  local what="$1" pattern="$2" pids
  pids="$(pgrep -f "$pattern" || true)"
  [[ -z "$pids" ]] && return
  echo "Stopping $what: $(echo "$pids" | tr '\n' ' ')"
  kill -TERM $pids 2>/dev/null || true
  for _ in {1..50}; do
    pgrep -f "$pattern" >/dev/null || return 0
    sleep 0.1
  done
  pids="$(pgrep -f "$pattern" || true)"
  [[ -n "$pids" ]] && echo "Killing $what that didn't stop: $(echo "$pids" | tr '\n' ' ')"
  kill -KILL $pids 2>/dev/null || true
}

# The app first, so its supervisor can't restart the daemon being stopped.
stop "the app" "$APP_PATTERN"
stop "daemons" "$DAEMON_PATTERN"
stop "currents" "$CURRENT_PATTERN"

# With every daemon stopped, a socket still there is stale (left by one that was killed).
SOCKET="${TIDELINE_HOME:-$HOME/Library/Application Support/Tideline}/tideline.sock"
rm -f "$SOCKET"
open "$APP"

for _ in {1..150}; do
  if [[ -S "$SOCKET" ]]; then
    echo "Tideline is running: daemon $(pgrep -f "$DAEMON_PATTERN" | tr '\n' ' ')"
    exit 0
  fi
  sleep 0.2
done
echo "The app opened, but no daemon came up within 30s. Its log: ~/Library/Logs/Tideline/daemon.log" >&2
exit 1
