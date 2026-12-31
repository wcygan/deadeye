#!/bin/bash
# Live inspection and control CLI for a running Deadeye (--dev / DEADEYE_DEV=1) instance.
# Uses only local atomic files under $DEADEYE_HOME/dev/ (zero network sockets).
set -euo pipefail

ROOT="${DEADEYE_HOME:-$HOME/Library/Application Support/Deadeye}"
DEV_DIR="$ROOT/dev"
CMD_FILE="$DEV_DIR/cmd.json"
ACK_FILE="$DEV_DIR/ack.json"
SESSION_FILE="$ROOT/session.json"
TIMEOUT_MS="${DEADEYE_CTL_TIMEOUT_MS:-3000}"

usage() {
  cat >&2 <<'EOF'
Usage: scripts/ctl.sh <command> [args...]
  state                                      Print live state (falls back to session.json if stopped)
  go <library|saved|overview|radar|world|settings> [--match KEY]
  review player|death|bookmark N             Click a visible 1-based row in the current view
  review install|pause                       Press the CS2 map download buttons in 2D, 3D or Settings
  review failures                            Open the list of failed imports in the library
  review storage                             Scroll to replay storage in Settings
  review cache N                             Review one of the three largest replay caches (1–3)
  review clear                               Confirm clearing the verified replay cache
  review lead|event|switch|mark|save         Use replay shortcuts or Return in a new note
  review note TEXT                           Type into the focused new bookmark field
  seek [--round N] [--tick T] [--player ID] [--slot 1-10] [--camera eyes|follow|free]
  play | pause
  camera <eyes|follow|free>
  dock <on|off>
  xray <on|off>
  screenshot [PATH]                          Capture live Retina PNG of the running window
  quit                                       Flush session.json and exit gracefully
EOF
  exit 2
}

(( $# >= 1 )) || usage
ACTION="$1"
shift

# Fast offline fallback for `state` if no dev instance responds.
send_cmd() {
  local payload="$1"
  local req_id="$2"
  local fallback_session="${3:-0}"
  mkdir -p "$DEV_DIR"
  local t0
  t0=$(python3 -c 'import time; print(int(time.perf_counter() * 1000))')
  local tmp="$DEV_DIR/.cmd.$$.tmp"
  printf '%s' "$payload" > "$tmp"
  mv "$tmp" "$CMD_FILE"

  local deadline=$((t0 + TIMEOUT_MS))
  while true; do
    if [[ -f "$ACK_FILE" ]]; then
      local matched
      matched=$(python3 - "$ACK_FILE" "$req_id" <<'PYEOF'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    if str(data.get("id")) == sys.argv[2]:
        print(json.dumps(data, indent=2))
        sys.exit(0)
except Exception:
    pass
sys.exit(1)
PYEOF
      ) && {
        local t1
        t1=$(python3 -c 'import time; print(int(time.perf_counter() * 1000))')
        printf '%s\n' "$matched"
        printf 'ctl_rtt_ms=%d\n' "$((t1 - t0))" >&2
        return 0
      }
    fi
    local now
    now=$(python3 -c 'import time; print(int(time.perf_counter() * 1000))')
    if (( now >= deadline )); then
      rm -f "$CMD_FILE"
      if (( fallback_session )) && [[ -f "$SESSION_FILE" ]]; then
        cat "$SESSION_FILE"
        printf '\n(deadeye --dev not responding; showing last saved %s)\n' "$SESSION_FILE" >&2
        return 0
      fi
      echo "Timed out waiting for live Deadeye (--dev) after ${TIMEOUT_MS}ms." >&2
      return 1
    fi
    sleep 0.015
  done
}

REQ_ID=$(python3 -c 'import time; print(int(time.time() * 1_000_000))')

case "$ACTION" in
  state)
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":"state","page":"","key":"","round":0,"tick":-1,"player":0,"slot":0,"camera":"","flag":False,"path":""}))' "$REQ_ID")
    send_cmd "$PAYLOAD" "$REQ_ID" 1
    ;;
  go)
    (( $# >= 1 )) || usage
    PAGE="$1"; shift
    KEY=""
    while (( $# )); do
      case "$1" in
        --match) KEY="${2:?missing match key}"; shift 2 ;;
        *) usage ;;
      esac
    done
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":"go","page":sys.argv[2],"key":sys.argv[3],"round":0,"tick":-1,"player":0,"slot":0,"camera":"","flag":False,"path":""}))' "$REQ_ID" "$PAGE" "$KEY")
    RESP=$(send_cmd "$PAYLOAD" "$REQ_ID" 0)
    printf '%s\n' "$RESP"
    # If `go` triggered an async match load, wait until the match is ready before returning.
    if printf '%s' "$RESP" | grep -q '"opening '; then
      for _ in $(seq 1 60); do
        sleep 0.05
        POLL_ID=$(python3 -c 'import time; print(int(time.time() * 1_000_000))')
        POLL_PAY=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":"state","page":"","key":"","round":0,"tick":-1,"player":0,"slot":0,"camera":"","flag":False,"path":""}))' "$POLL_ID")
        POLL_RESP=$(send_cmd "$POLL_PAY" "$POLL_ID" 0 2>/dev/null || true)
        if printf '%s' "$POLL_RESP" | grep -q '"round": [1-9]'; then
          break
        fi
      done
    fi
    ;;
  review)
    (( $# >= 1 )) || usage
    CONTROL="$1"; shift
    SLOT=0; TEXT=""
    case "$CONTROL" in
      player|death|bookmark) [[ $# == 1 && "$1" =~ ^[1-9][0-9]{0,4}$ ]] || usage; SLOT="$1" ;;
      cache) [[ $# == 1 && "$1" =~ ^[1-3]$ ]] || usage; SLOT="$1" ;;
      storage|clear|install|pause|failures|lead|event|switch|mark|save) (( $# == 0 )) || usage ;;
      note) (( $# == 1 )) || usage; TEXT="$1" ;;
      *) usage ;;
    esac
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps(dict(id=int(sys.argv[1]), action="review", control=sys.argv[2], slot=int(sys.argv[3]), text=sys.argv[4])))' "$REQ_ID" "$CONTROL" "$SLOT" "$TEXT")
    send_cmd "$PAYLOAD" "$REQ_ID" 0
    ;;
  seek)
    ROUND=0; TICK=-1; PLAYER=0; SLOT=0; CAMERA=""
    while (( $# )); do
      case "$1" in
        --round)  ROUND="${2:?}"; shift 2 ;;
        --tick)   TICK="${2:?}"; shift 2 ;;
        --player) PLAYER="${2:?}"; shift 2 ;;
        --slot)   SLOT="${2:?}"; shift 2 ;;
        --camera) CAMERA="${2:?}"; shift 2 ;;
        *) usage ;;
      esac
    done
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":"seek","page":"","key":"","round":int(sys.argv[2]),"tick":int(sys.argv[3]),"player":int(sys.argv[4]),"slot":int(sys.argv[5]),"camera":sys.argv[6],"flag":False,"path":""}))' "$REQ_ID" "$ROUND" "$TICK" "$PLAYER" "$SLOT" "$CAMERA")
    send_cmd "$PAYLOAD" "$REQ_ID" 0
    ;;
  play|pause|quit)
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":sys.argv[2],"page":"","key":"","round":0,"tick":-1,"player":0,"slot":0,"camera":"","flag":False,"path":""}))' "$REQ_ID" "$ACTION")
    send_cmd "$PAYLOAD" "$REQ_ID" 0
    ;;
  camera)
    (( $# == 1 )) || usage
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":"camera","page":"","key":"","round":0,"tick":-1,"player":0,"slot":0,"camera":sys.argv[2],"flag":False,"path":""}))' "$REQ_ID" "$1")
    send_cmd "$PAYLOAD" "$REQ_ID" 0
    ;;
  dock|xray)
    (( $# == 1 )) || usage
    FLAG="False"
    [[ "$1" == "on" || "$1" == "true" || "$1" == "1" ]] && FLAG="True"
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":sys.argv[2],"page":"","key":"","round":0,"tick":-1,"player":0,"slot":0,"camera":"","flag":(sys.argv[3]=="True"),"path":""}))' "$REQ_ID" "$ACTION" "$FLAG")
    send_cmd "$PAYLOAD" "$REQ_ID" 0
    ;;
  screenshot)
    OUT_PATH="${1:-$DEV_DIR/live-$REQ_ID.png}"
    mkdir -p "$(dirname "$OUT_PATH")"
    if [[ -e "$OUT_PATH" || -L "$OUT_PATH" ]]; then
      echo "Choose an unused screenshot path." >&2
      exit 1
    fi
    PAYLOAD=$(python3 -c 'import json,sys; print(json.dumps({"id":int(sys.argv[1]),"action":"screenshot","page":"","key":"","round":0,"tick":-1,"player":0,"slot":0,"camera":"","flag":False,"path":sys.argv[2]}))' "$REQ_ID" "$OUT_PATH")
    send_cmd "$PAYLOAD" "$REQ_ID" 0
    ;;
  *)
    usage
    ;;
esac
