#!/bin/bash
# Use an isolated disposable library. Only temporary copies are damaged here.
set -euo pipefail
if [[ $# != 1 || ! -f "$1" || ! -x /usr/bin/sandbox-exec ]]; then
  echo "Usage on macOS: scripts/verify-offline.sh /path/to/a/complete.dem" >&2
  exit 2
fi
source_file="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."
bin="${DEADEYE_EXE:-$PWD/deadeye}"
test -x "$bin"
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-offline.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export DEADEYE_HOME="$scratch/library"
db="$DEADEYE_HOME/library.sqlite3"
offline() {
  /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' "$bin" "$@"
}
expect_exit() {
  local expected=$1 rc=0
  shift
  offline "$@" >"$scratch/error" 2>&1 || rc=$?
  if [[ "$rc" != "$expected" ]]; then
    cat "$scratch/error" >&2
    echo "Expected exit $expected, got $rc." >&2
    return 1
  fi
}
query() {
  # A closed WAL database can need fresh sidecars even for a query.
  # Only the disposable library is opened here.
  test -f "$db"
  /usr/bin/sqlite3 -bail -cmd 'PRAGMA query_only=ON' "$db" "$1"
}
before=$(cksum <"$source_file")
mkdir -p "$scratch/folder/one/deeper"
cp -c "$source_file" "$scratch/folder/one/deeper/review.dem" 2>/dev/null || cp "$source_file" "$scratch/folder/one/deeper/review.dem"
ln "$scratch/folder/one/deeper/review.dem" "$scratch/folder/renamed ★.DEM"
ln -s "$scratch/folder" "$scratch/folder/one/link"
ln -s "$scratch/folder/renamed ★.DEM" "$scratch/folder/extra.dem"
printf 'not a match' > "$scratch/folder/not a demo.txt"
offline --import "$scratch/folder" >"$scratch/import" 2>&1
test "$(grep -c '^ready ' "$scratch/import")" -eq 1
test "$(grep -c '^duplicate ' "$scratch/import")" -eq 1
test "$(query 'select count(*) from matches')" = 1
key=$(query 'select digest from matches')
[[ "$key" =~ ^[0-9a-f]{48}$ ]]
cache="$DEADEYE_HOME/cache/$key.bhc"
test -s "$cache"
# A wrong location cannot replace another cache or update an existing row.
before_cache=$(cksum <"$cache")
wrong=000000000000000000000000000000000000000000000000
expect_exit 1 --rebuild "$DEADEYE_HOME" wrong "$scratch/folder/renamed ★.DEM" "$wrong"
test "$(cksum <"$cache")" = "$before_cache"
test ! -e "$DEADEYE_HOME/cache/$wrong.bhc"
test "$(query 'select digest from matches')" = "$key"
offline --rebuild "$DEADEYE_HOME" right "$scratch/folder/renamed ★.DEM" "$key"
test -s "$cache"
# Reopen in a new process without either source file or any map assets.
mv "$scratch/folder" "$scratch/moved"
export DEADEYE_MAPS="$scratch/no-artist-files"
export DEADEYE_SPATIAL_ROOT="$scratch/no-spatial-files"
export DEADEYE_PACKS_DIR="$scratch/no-pack-files"
for screen in overview radar world; do
  offline --capture "$scratch/$screen.png" --page "$screen" --width 1080 --height 700
  test -s "$scratch/$screen.png"
done
# An impossible request must never produce a plausible but incorrect view.
expect_exit 3 --capture "$scratch/invalid.png" --page radar --tick 2147483647
expect_exit 3 --capture "$scratch/invalid.png" --page overview --player 2147483647
expect_exit 3 --capture "$scratch/invalid.png" --page world --match "$wrong"
expect_exit 3 --capture "$scratch/invalid.png" --page radar --other-round 2147483647
test ! -e "$scratch/invalid.png"
expect_exit 7 --benchmark 3 --page radar
expect_exit 7 --benchmark 3 --page world
# Never overwrite a previous capture or follow a link to the recording.
original=$(cksum <"$scratch/overview.png")
expect_exit 6 --capture "$scratch/overview.png"
test "$(cksum <"$scratch/overview.png")" = "$original"
ln -s "$scratch/moved/renamed ★.DEM" "$scratch/source.png"
expect_exit 6 --capture "$scratch/source.png"
# One bad import must not damage the previous review.
printf 'bad' >"$scratch/invalid.dem"
head -c 4096 "$source_file" >"$scratch/short.dem"
expect_exit 2 --import "$scratch/invalid.dem" "$scratch/short.dem" "$scratch/missing.dem"
test "$(grep -c '^failed ' "$scratch/error")" -eq 3
test "$(query 'select count(*) from matches')" = 1
offline --capture "$scratch/still-valid.png" --page overview
# Truncate only our disposable derived cache and verify safe repair.
printf 'bad cache' >"$cache"
expect_exit 3 --capture "$scratch/broken.png" --page radar
test ! -f "$scratch/broken.png"
offline --import "$scratch/moved/renamed ★.DEM" >"$scratch/rebuild" 2>&1
offline --capture "$scratch/restored.png" --page overview --width 1080 --height 700
cmp "$scratch/overview.png" "$scratch/restored.png"
test "$(query 'pragma integrity_check')" = ok
test "$(query 'select count(*) from matches')" = 1
test "$(cksum <"$scratch/moved/renamed ★.DEM")" = "$before"
test "$(cksum <"$source_file")" = "$before"
echo "Offline folder, duplicate, cache repair, missing assets, rejected inputs and source checks passed."
