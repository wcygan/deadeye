#!/bin/bash
# Called from the repository root by just. All stages use one release executable.
set -euo pipefail
umask 077
fail() { echo "$1" >&2; exit 1; }

case "${1:-}:$#" in
  recovery:2) demo=$2 ;;
  soak:3) demo=$2 ;;
  foundations:4)
    demo=$3
    [[ -d "$2" ]] || fail "Choose a demo corpus directory."
    [[ -s "$4/import.json" && -s "$4/library-2000.json" && -s "$4/library-10000.json" ]] ||
      fail "Record a full reference baseline first. See TESTING.md."
    ;;
  *) fail "Use just recovery DEMO, just soak DEMO CYCLES or just foundations CORPUS DEMO BASELINE." ;;
esac
[[ -f "$demo" && -r "$demo" ]] || fail "Choose a readable demo."
[[ "$demo" == /* ]] || demo="$PWD/$demo"

work=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-foundations.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work/" DEADEYE_HOME="$work/home"
unset DEADEYE_DEV BLOOD_UI_METAL_TRACE
if [[ -z ${DEADEYE_EXE:-} ]]; then
  export DEADEYE_EXE="$work/deadeye"
  blood build --opt 3 --lto thin -o "$DEADEYE_EXE"
elif [[ "$DEADEYE_EXE" != /* ]]; then
  export DEADEYE_EXE="$PWD/$DEADEYE_EXE"
fi
[[ -f "$DEADEYE_EXE" && -x "$DEADEYE_EXE" ]] || fail "Missing or non-executable Deadeye release."

if [[ $1 == soak ]]; then
  python3 -B scripts/soak.py "$demo" --cycles "$3"
  exit 0
fi

python3 -B scripts/test-integrity.py
scripts/test-interruption.sh "$demo"
python3 -B scripts/test-recovery.py "$demo"
python3 -B scripts/test-upgrades.py "$demo"
if [[ $1 == foundations ]]; then
  (cd scripts && python3 -B -m unittest test_perf_gate test_soak)
  python3 -B scripts/verify-storage.py "$demo"
  python3 -B scripts/soak.py "$demo"
  scripts/perf-gate.sh --compare="$4" -- "$2" "$demo"
fi
