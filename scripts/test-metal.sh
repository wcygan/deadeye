#!/bin/bash
# Compile and run the standalone renderer checks without touching an app bundle.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
if [[ $(uname -s) != Darwin ]]; then
  echo "Metal checks require macOS." >&2
  exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-metal.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR="$work/" DEADEYE_HOME="$work/home"

run_test() {
  local name=$1
  shift
  echo "Running test-$name"
  xcrun clang -O2 -std=c23 -fobjc-arc -Wall -Wextra -Werror -mmacosx-version-min=15.0 \
    -framework Foundation -framework Metal "scripts/test-$name.m" "$@" -o "$work/test-$name"
  MTL_DEBUG_LAYER=1 "$work/test-$name"
}

run_test blend
run_test hiz
run_test uploads native/metal/m3_upload.m
run_test metal-recovery native/metal/m3_upload.m
