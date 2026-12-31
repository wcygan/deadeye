#!/bin/bash
# Import a complete demo folder, then open every cached review in a new
# process offline. Requires local radar files for all maps in the collection.
set -euo pipefail
umask 077
start=(--round 1)
states=0
while (( $# > 1 )); do
  case "$1" in
    --first-death) start=(--player 1 --death 1) ;;
    --states) states=1 ;;
    *) break ;;
  esac
  shift
done
if [[ $# != 1 || ! -d "$1" || ! -x /usr/bin/sandbox-exec ]]; then
  echo 'Usage on macOS: scripts/verify-collection.sh [--first-death] [--states] FOLDER' >&2
  exit 2
fi
bin="${DEADEYE_EXE:-$(cd "$(dirname "$0")/.." && pwd)/deadeye}"
[[ -x "$bin" ]] || { echo 'Build the optimized executable first.' >&2; exit 1; }
scratch=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-collection.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export DEADEYE_HOME="$scratch/data"
db="$DEADEYE_HOME/library.sqlite3"
offline=(/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$bin")
query() {
  # Only called after writer exit. macOS SQLite can reject a read-only open
  # with no WAL. Immutable mode would hide outstanding WAL frames.
  local target=library.sqlite3
  if [[ ! -s "$db-wal" ]]; then target='file:library.sqlite3?immutable=1'; fi
  (cd "$DEADEYE_HOME" && /usr/bin/sqlite3 -batch -bail -readonly -init /dev/null "$target" "$1")
}
echo 'Importing into a new local library with networking disabled.'
if ! /usr/bin/time -l "${offline[@]}" --import "$1" >"$scratch/import" 2>&1; then
  grep -E '^failed|[Ee]rror|[Uu]nreadable|No demos' "$scratch/import" >&2 || :
  echo 'Import failed. Check for incomplete demos or insufficient disk space.' >&2
  exit 1
fi
grep -E 'real +|maximum resident set size|peak memory footprint' "$scratch/import"
test "$(query 'PRAGMA integrity_check')" = ok
n=$(query 'SELECT COUNT(*) FROM matches')
test "$n" -gt 0
test "$n" -eq "$(grep -c '^ready ' "$scratch/import")"
duplicates=$(grep -c '^duplicate ' "$scratch/import" || :)
echo "$n distinct recordings, $duplicates duplicate attempts"
query 'SELECT SUM(bytes) || " demo bytes, " || SUM(rounds) || " rounds, " ||
       SUM(rounds>24) || " over 24 rounds, " || SUM(partial) || " partial" FROM matches'
query 'SELECT map,COUNT(*),SUM(rounds) FROM matches GROUP BY map ORDER BY map'
find "$DEADEYE_HOME/cache" -type f -name '*.bhc' -exec stat -f '%z' {} + |
  awk '{size+=$1} END {printf "%.0f cache bytes\n",size}'
query 'SELECT digest,map,rounds FROM matches ORDER BY map,rounds' >"$scratch/keys"
i=0
failures=0
: > "$scratch/times"
while IFS='|' read -r key map rounds; do
  i=$((i + 1))
  if "${offline[@]}" --benchmark 3 --match "$key" --width 1080 --height 700 "${start[@]}" >"$scratch/replay" 2>&1; then
    awk -F'[= ]' '/^first_frame_us=/ {print $2}' "$scratch/replay" >>"$scratch/times"
  else
    echo "Could not measure review $i ($map, $rounds rounds)." >&2
    cat "$scratch/replay" >&2
    failures=$((failures+1))
  fi
done <"$scratch/keys"
seen=$(wc -l <"$scratch/times")
echo "$((seen)) of $n reopened through a completed frame"
test "$failures" -eq 0 && test "$seen" -eq "$n" || exit 1
sort -n "$scratch/times" | awk '
  {ms[NR]=$1/1000}
  END {printf "First frame (ms) min %.3f, median %.3f, p95 %.3f, max %.3f\n",
        ms[1], ms[int((NR+1)/2)], ms[int((95*NR+99)/100)], ms[NR]}'
if (( states )); then
  echo 'Checking sampled positions, player histories and event transitions against the imported data.'
  (
    cd "$(dirname "$0")/.."
    export PATH="$HOME/.blood/bin:$PATH"
    BLOOD_NO_VERDICT_CACHE=1 DEADEYE_TEST_COLLECTION="$DEADEYE_HOME" \
      blood test --release --timeout 900 --show-output -k 'cached replay matches sampled players'
  )
fi
test "$(query 'PRAGMA integrity_check')" = ok
