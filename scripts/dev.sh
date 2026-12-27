#!/bin/bash
# Fast incremental dev loop for Deadeye:
# 1. Incremental `blood build --dev -o ./deadeye` (with optional BLOOD_DAEMON=1)
# 2. Gracefully stops any running dev instance so session.json flushes cleanly
# 3. Relaunches `./deadeye --dev` restoring your exact screen, match, round, tick, player & camera
# 4. Reports phase-by-phase wall-clock latency (build_ms, stop_ms, launch_ms, total_ms)
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.blood/bin:$PATH"

ROOT="${DEADEYE_HOME:-$HOME/Library/Application Support/Deadeye}"
PID_FILE="$ROOT/dev/dev.pid"
LOG_FILE="$ROOT/dev/dev.log"
WATCH=0
NO_BUILD=0
RELEASE=0
EXTRA_ARGS=()

while (( $# )); do
  case "$1" in
    --watch)    WATCH=1; shift ;;
    --no-build) NO_BUILD=1; shift ;;
    --release)  RELEASE=1; shift ;;
    --help|-h)
      echo "Usage: scripts/dev.sh [--watch] [--no-build] [--release] [-- deadeye-args...]" >&2
      exit 0
      ;;
    --) shift; EXTRA_ARGS+=("$@"); break ;;
    *)  EXTRA_ARGS+=("$1"); shift ;;
  esac
done

now_ms() { python3 -c 'import time; print(int(time.perf_counter() * 1000))'; }

stop_running() {
  local t0
  t0=$(now_ms)
  if [[ -f "$PID_FILE" ]]; then
    local pid
    pid=$(cat "$PID_FILE" 2>/dev/null || true)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      DEADEYE_CTL_TIMEOUT_MS=1200 scripts/ctl.sh quit >/dev/null 2>&1 || kill -TERM "$pid" 2>/dev/null || true
      for _ in $(seq 1 40); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.025
      done
      kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
  fi
  echo $(( $(now_ms) - t0 ))
}

build_once() {
  local t0
  t0=$(now_ms)
  if (( ! NO_BUILD )); then
    if (( RELEASE )); then
      blood build -o ./deadeye >&2
    else
      blood build --dev -o ./deadeye >&2
    fi
  fi
  echo $(( $(now_ms) - t0 ))
}

launch_once() {
  local t0
  t0=$(now_ms)
  mkdir -p "$ROOT/dev"
  rm -f "$ROOT/dev/cmd.json" "$ROOT/dev/ack.json"
  local want_key=""
  if [[ -f "$ROOT/session.json" ]]; then
    want_key=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("key",""))' "$ROOT/session.json" 2>/dev/null || true)
  fi
  # Reuse bundled local map crests/banners/radars when present and user hasn't set DEADEYE_MAPS.
  if [[ -z "${DEADEYE_MAPS:-}" && -d "$PWD/dist/Deadeye.app/Contents/Resources/maps" ]]; then
    export DEADEYE_MAPS="$PWD/dist/Deadeye.app/Contents/Resources/maps"
  fi
  export DEADEYE_DEV=1
  nohup ./deadeye --dev "${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}" >"$LOG_FILE" 2>&1 </dev/null &
  local pid=$!
  echo "$pid" > "$PID_FILE"

  # Wait until the live dev control channel responds (and any restored match finishes loading).
  local ready=0
  for _ in $(seq 1 120); do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "Deadeye exited early during launch. See $LOG_FILE:" >&2
      tail -n 30 "$LOG_FILE" >&2 || true
      return 1
    fi
    local resp
    if resp=$(DEADEYE_CTL_TIMEOUT_MS=150 scripts/ctl.sh state 2>/dev/null); then
      if [[ -z "$want_key" ]] || printf '%s' "$resp" | grep -q "\"key\": \"$want_key\""; then
        ready=1
        break
      fi
    fi
    sleep 0.05
  done
  local elapsed=$(( $(now_ms) - t0 ))
  if (( ! ready )); then
    echo "Warning: Deadeye launched (pid $pid) but did not finish restoring within 6s." >&2
  fi
  echo "$elapsed"
}

cycle_once() {
  local t_all build_ms stop_ms launch_ms total_ms
  t_all=$(now_ms)
  if (( ! NO_BUILD )); then
    local tb0
    tb0=$(now_ms)
    if (( RELEASE )); then
      blood build -o ./deadeye >&2
    else
      blood build --dev -o ./deadeye >&2
    fi
    build_ms=$(( $(now_ms) - tb0 ))
  else
    build_ms=0
  fi
  stop_ms=$(stop_running)
  launch_ms=$(launch_once)
  total_ms=$(( $(now_ms) - t_all ))
  printf 'dev-loop: build=%dms  stop=%dms  launch=%dms  total=%dms  pid=%s\n' \
    "$build_ms" "$stop_ms" "$launch_ms" "$total_ms" "$(cat "$PID_FILE" 2>/dev/null || echo -)"
}

snapshot_mtime() {
  python3 - <<'PYEOF'
import os
sig = []
for root in ("app", "worker", "native"):
    if not os.path.isdir(root): continue
    for dirpath, _, files in os.walk(root):
        for f in sorted(files):
            if f.endswith((".blood", ".m", ".c", ".h")):
                p = os.path.join(dirpath, f)
                try:
                    sig.append(f"{p}:{os.stat(p).st_mtime_ns}")
                except OSError:
                    pass
if os.path.isfile("main.blood"):
    sig.append(f"main.blood:{os.stat('main.blood').st_mtime_ns}")
print(hash(tuple(sig)))
PYEOF
}

cycle_once

if (( WATCH )); then
  echo "Watching app/, worker/, native/, main.blood for changes (Ctrl-C to stop)..."
  LAST=$(snapshot_mtime)
  while true; do
    sleep 0.35
    CUR=$(snapshot_mtime)
    if [[ "$CUR" != "$LAST" ]]; then
      LAST="$CUR"
      echo "Change detected — rebuilding & hot-restarting at your current spot..."
      cycle_once || true
    fi
  done
fi
