#!/bin/bash
# Usage: scripts/perf-gate.sh (--record NEW_DIR | --compare DIR | --control-import | --alternate-import CANDIDATE_BIN) [OPTIONS] CORPUS DEMO
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
skip_build=0
prev=""
for arg in "$@"; do
  if [[ $arg == --help || $arg == -h ]]; then
    skip_build=1
  elif [[ $arg == --alternate-import=* ]]; then
    cand=${arg#--alternate-import=}
    if [[ ! -f $cand || ! -x $cand ]]; then
      echo 'Candidate binary is missing or not executable.' >&2
      exit 1
    fi
  elif [[ $prev == --alternate-import ]]; then
    if [[ ! -f $arg || ! -x $arg ]]; then
      echo 'Candidate binary is missing or not executable.' >&2
      exit 1
    fi
  fi
  prev=$arg
done
if [[ $prev == --alternate-import ]]; then
  echo 'Missing candidate binary after --alternate-import.' >&2
  exit 1
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-gate.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work/" DEADEYE_HOME="$work/home"
unset DEADEYE_DEV BLOOD_UI_METAL_TRACE
if [[ $skip_build -eq 0 ]]; then
  (cd "$here/.." && blood build --opt 3 --lto thin -o "$work/deadeye") >"$work/build.log" 2>&1 || {
    echo 'Release build failed. Run blood build --opt 3 --lto thin for diagnostics.' >&2
    exit 1
  }
fi
python3 -B "$here/perf_gate.py" "$work/deadeye" "$@"
