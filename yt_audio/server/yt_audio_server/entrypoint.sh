#!/bin/sh
# Runs the API and keeps yt-dlp current, restarting uvicorn when it updates.
#   YTDLP_CHANNEL=stable   (default) pinned version from requirements.txt is
#                          upgraded to the latest stable release daily.
#   YTDLP_CHANNEL=nightly  follow yt-dlp nightly (faster YouTube fixes,
#                          less vetted).
#   YTDLP_CHANNEL=pinned   never auto-update.
#   YTDLP_UPDATE_INTERVAL  seconds between update checks (default 86400).
set -u

CHANNEL="${YTDLP_CHANNEL:-stable}"
INTERVAL="${YTDLP_UPDATE_INTERVAL:-86400}"

update() {
  case "$CHANNEL" in
    nightly) pip install -q -U --pre "yt-dlp[default]" bgutil-ytdlp-pot-provider ;;
    stable) pip install -q -U "yt-dlp[default]" bgutil-ytdlp-pot-provider ;;
    *) return 0 ;;
  esac
}

version() { python -c "import yt_dlp; print(yt_dlp.version.__version__)"; }

start() {
  uvicorn app:app --host 0.0.0.0 --port "${PORT:-8080}" --proxy-headers --no-access-log &
  PID=$!
}

trap 'kill "$PID" 2>/dev/null; exit 0' TERM INT

update || echo "yt-dlp update failed, continuing with $(version)"
echo "Starting with yt-dlp $(version) (channel: $CHANNEL)"
start

while true; do
  sleep "$INTERVAL" &
  wait $!
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "uvicorn exited, restarting"
    start
    continue
  fi
  before="$(version)"
  update || { echo "yt-dlp update failed"; continue; }
  after="$(version)"
  if [ "$before" != "$after" ]; then
    echo "yt-dlp updated $before -> $after, restarting"
    kill "$PID"
    wait "$PID" 2>/dev/null
    start
  fi
done
