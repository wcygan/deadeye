#!/bin/bash
# Measure the installed rendering path with a private, disposable library.
set -euo pipefail
umask 077
usage() {
  echo 'Usage: scripts/measure.sh [--world] [--window] [--during-import FILE_OR_FOLDER] [--death N] FILE.dem' >&2
  exit 2
}
world=0
window=0
during=
start=(--round 1)
while (( $# > 1 )); do
  case "$1" in
    --world) world=1; shift ;;
    --window) window=1; shift ;;
    --during-import) during=$2; window=1; shift 2 ;;
    --death) start=(--death "$2"); shift 2 ;;
    *) usage ;;
  esac
done
[[ $# == 1 && -f "$1" ]] || usage
[[ -z "$during" || -f "$during" || -d "$during" ]] || usage
demo="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
bin="${DEADEYE_EXE:-$(cd "$(dirname "$0")/.." && pwd)/deadeye}"
[[ -x "$bin" ]] || { echo 'Build the optimized executable first.' >&2; exit 1; }
scratch=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-measure.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export DEADEYE_HOME="$scratch/data"
echo "$(sw_vers -productName) $(sw_vers -productVersion), $(sysctl -n machdep.cpu.brand_string), $(sysctl -n hw.memsize) bytes RAM"
echo "Demo size $(stat -f %z "$demo") bytes"
run() {
  local label=$1 rc=0
  shift
  echo
  echo "$label"
  /usr/bin/time -l "$bin" --width 1440 --height 900 "${start[@]}" "$@" >"$scratch/result" 2>&1 || rc=$?
  if (( rc )); then cat "$scratch/result" >&2; exit "$rc"; fi
  grep -E '^(first_frame|seek_|playback_|Window playback|while_importing|tick_to_submit)|real +|maximum resident set size|peak memory footprint' "$scratch/result"
}
run 'New library including import' --page radar --benchmark 300 "$demo"
run 'Cached replay' --page radar --benchmark 300
run 'Cached replay at 2x backing' --page radar --retina --benchmark 300
if (( world )); then run 'Cached 3D Follow camera' --page world --benchmark 300; fi
if (( window )); then
  run 'Visible 2D submissions' --page radar --pace 360
  if (( world )); then run 'Visible 3D submissions' --page world --pace 360; fi
fi
if [[ -n "$during" ]]; then
  run 'Visible 2D submissions with imports' --page radar --pace 480 --during-import "$during"
  grep -q '^while_importing ' "$scratch/result" || { echo 'The two workloads did not overlap.' >&2; exit 1; }
  n=$(/usr/bin/sqlite3 -readonly "$DEADEYE_HOME/library.sqlite3" 'SELECT COUNT(*) FROM matches')
  echo "$((n-1)) additional unique recordings finished importing during the run."
  if (( n == 1 )); then
    echo 'No new recording was added. Check the input and run again with a different complete file.' >&2
    exit 1
  fi
fi
