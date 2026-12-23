#!/usr/bin/env bash
# Guaranteed setup execution (2026-12-23): setup used to run only when
# the RunPod template start command was manually set to
# crew-mentor-setup.sh; forgetting it meant no piFlow symlink, no model
# paths, no workflows. This entrypoint always launches setup (single
# instance, flock inside setup.sh) in the background, then execs the
# base image start script. Base image (runpod/comfyui) entrypoint is
# tini -- /start.sh with no CMD, so Dockerfile keeps tini and points it
# here instead of /start.sh.
set -u

SETUP="${CREW_MENTOR_SETUP:-/usr/local/bin/crew-mentor-setup.sh}"
BASE_START="${CREW_MENTOR_BASE_START:-/start.sh}"
LOG="${CREW_MENTOR_SETUP_LOG:-/tmp/crew-mentor-setup.log}"

# A template start command of crew-mentor-setup.sh arrives here as
# arguments; setup is already launched below, so drop it and still run
# the base start script (otherwise ComfyUI/Jupyter never come up).
case "${1:-}" in
  crew-mentor-setup.sh|*/crew-mentor-setup.sh) shift ;;
esac

if [ -x "$SETUP" ]; then
  echo "[entrypoint] launching crew-mentor setup in background (log: $LOG)"
  nohup "$SETUP" >> "$LOG" 2>&1 &
else
  echo "[entrypoint] ERROR setup script missing: $SETUP" >&2
fi

if [ "$#" -gt 0 ]; then
  exec "$@"
fi
if [ -x "$BASE_START" ]; then
  exec "$BASE_START"
fi
echo "[entrypoint] ERROR base start script missing: $BASE_START; idling so setup/logs stay inspectable" >&2
exec sleep infinity
