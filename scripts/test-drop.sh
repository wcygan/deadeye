#!/bin/bash
# Run against the same Objective-C bridge that ships in the application.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -s) != Darwin ]]; then
  echo "The AppKit drop test requires macOS." >&2
  exit 2
fi

mkdir -p .local
work=$(mktemp -d "$PWD/.local/test-drop.XXXXXXXX")
file="$work/Round #1 100% ★.dem"
folder="$work/回放 folder"
cleanup() {
  if [[ -f "$file" ]]; then rm "$file"; fi
  if [[ -d "$folder" ]]; then rmdir "$folder"; fi
  if [[ -f "$work/test-drop" ]]; then rm "$work/test-drop"; fi
  rmdir "$work"
}
trap cleanup EXIT
touch "$file"
mkdir "$folder"
xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror \
  -framework Foundation -framework AppKit -framework QuartzCore \
  scripts/test-drop.m native/desktop.m -o "$work/test-drop"
"$work/test-drop" "$file" "$folder"
