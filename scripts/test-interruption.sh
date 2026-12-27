#!/bin/bash
# Pause the batch writer while its parser finishes, then terminate it before
# the SQLite insert. This exercises process recovery. Power loss is untested.
set -euo pipefail
if [[ $(uname -s) != Darwin || $# != 1 || ! -f "${1:-}" || ! -r "${1:-}" ]]; then
  echo "Usage on macOS: scripts/test-interruption.sh /path/to/complete.dem" >&2
  exit 2
fi
source_file=$1
if [[ $source_file != /* ]]; then source_file="$PWD/$source_file"; fi
cd "$(dirname "$0")/.."
bin="${DEADEYE_EXE:-$PWD/deadeye}"
fail() { echo "Interruption test failed. $1" >&2; exit 1; }
[[ -x "$bin" ]] || fail "Build Deadeye first."

umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-interruption.XXXXXXXX")
writer=
runner=
owned() {
  local parent
  parent=$(ps -p "$1" -o ppid= 2>/dev/null) || return 1
  [[ ${parent//[[:space:]]/} == "$$" ]]
}
cleanup() {
  for pid in "$writer" "$runner"; do
    if [[ -n "$pid" ]] && owned "$pid"; then kill -KILL "$pid" 2>/dev/null || true; fi
  done
  rm -r "$scratch" </dev/null
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

signature() {
  stat -L -f '%d %i %z %m %c %p' "$1" && cksum <"$1"
}
query() {
  # Only called after writer exit. macOS SQLite can reject a read-only open
  # with no WAL. Immutable mode would hide outstanding WAL frames on retry.
  local target=library.sqlite3
  if [[ ! -s "$db-wal" ]]; then target='file:library.sqlite3?immutable=1'; fi
  (cd "$DEADEYE_HOME" && /usr/bin/sqlite3 -batch -readonly -init /dev/null "$target" "$1")
}
wait_bounded() {
  local pid=$1 deadline=$((SECONDS + 60))
  while kill -0 "$pid" 2>/dev/null; do
    (( SECONDS < deadline )) || return 124
    sleep 0.02
  done
  wait "$pid"
}
expect_exit() {
  local pid=$1 label=$2 expected=$3 rc=0
  wait_bounded "$pid" 2>/dev/null || rc=$?
  [[ $rc != 124 ]] || fail "Timed out waiting for $label."
  [[ $rc == "$expected" ]] || fail "Unexpected exit $rc during $label."
}
run_batch() {
  "$scratch/deadeye" --import "$scratch/batch" >"$scratch/$1" 2>&1 &
  runner=$!
  expect_exit "$runner" "$1" "$2"
  runner=
}

# The executable and its workers only see independent, read-only test files.
cp "$bin" "$scratch/deadeye"
before=$(signature "$source_file" 2>/dev/null) || fail "Cannot inspect the source."
mkdir "$scratch/batch"
for file in "$scratch/batch/first.dem" "$scratch/batch/renamed.dem"; do
  cp -c "$source_file" "$file" 2>/dev/null || cp "$source_file" "$file" 2>/dev/null || fail "Cannot copy the demo."
  [[ ! -L "$file" && ! "$file" -ef "$source_file" ]] || fail "Expected a private copy."
  chmod 400 "$file"
done
copies=$(stat -f '%i %z %m %c %p' "$scratch/batch/"*.dem)

check_setting() {
  if [[ $phase == existing ]]; then
    [[ $(query "SELECT value FROM settings WHERE name='interrupt_test'") == saved ]] ||
      fail "The existing setting was lost."
  fi
}

mkdir "$scratch/empty"
shopt -s nullglob
for phase in fresh existing; do
  export DEADEYE_HOME="$scratch/$phase"
  db="$DEADEYE_HOME/library.sqlite3"
  if [[ $phase == existing ]]; then
    # Opening an empty folder creates the library and reports no inputs.
    "$scratch/deadeye" --import "$scratch/empty" >"$scratch/setup" 2>&1 &
    runner=$!
    expect_exit "$runner" setup 2
    runner=
    /usr/bin/sqlite3 -batch -init /dev/null "$db" "INSERT INTO settings VALUES('interrupt_test','saved')"
    check_setting
  fi
  "$scratch/deadeye" --import "$scratch/batch" >"$scratch/first" 2>&1 &
  writer=$!
  deadline=$((SECONDS + 60))
  while true; do
    jobs=("$DEADEYE_HOME/jobs/"*.json)
    if (( ${#jobs[@]} >= 1 )); then break; fi
    kill -0 "$writer" 2>/dev/null || fail "No active import. Use a complete recording."
    (( SECONDS < deadline )) || fail "Timed out waiting for the first job."
    sleep 0.002
  done
  owned "$writer" || fail "The batch exited before interruption."
  kill -STOP "$writer"
  jobs=("$DEADEYE_HOME/jobs/"*.json)
  (( ${#jobs[@]} >= 1 )) || fail "The first job already completed. Use a longer demo."
  job=${jobs[0]}
  [[ -f "$job" ]] || fail "The first job already completed. Use a longer demo."
  run_batch contender 1
  grep -q 'library is already open' "$scratch/contender" || fail "No lock rejection."

  # Hold only the writer. Its active workers may complete and atomically publish caches.
  deadline=$((SECONDS + 60))
  while true; do
    all_done=1
    for jf in "$DEADEYE_HOME/jobs/"*.json; do
      if [[ $(plutil -extract complete raw "$jf" 2>/dev/null || echo false) != true ]]; then
        all_done=0
        break
      fi
    done
    if (( all_done == 1 )); then break; fi
    (( SECONDS < deadline )) || fail "The worker did not finish."
    sleep 0.02
  done
  [[ $(plutil -extract success raw "$job") == true ]] || fail "Use a complete, playable demo."
  key=$(plutil -extract key raw "$job")
  [[ "$key" =~ ^[0-9a-f]{48}$ ]] || fail "Unexpected cache key."
  cache="$DEADEYE_HOME/cache/$key.bhc"
  [[ -s "$cache" ]] || fail "Missing completed cache."
  cache_id=$(stat -f '%i %z %m' "$cache")
  owned "$writer" || fail "Lost the paused writer."
  kill -KILL "$writer"
  expect_exit "$writer" interruption 137
  writer=
  # On first launch the parent may be stopped before the empty file,
  # during WAL setup, or after the schema transaction. No partially
  # installed schema or committed match is allowed in any of those states.
  if [[ $phase == fresh && ! -e "$db" ]]; then
    [[ ! -s "$db-wal" && ! -s "$db-journal" ]] || fail "Journal without a database."
  elif [[ $phase == fresh && $(query 'PRAGMA user_version;') == 0 ]]; then
    state=$(query 'PRAGMA application_id; SELECT count(*) FROM sqlite_schema; PRAGMA integrity_check;')
    [[ $state == $'0\n0\nok' ]] || fail "The interrupted schema was partially installed."
  else
    rows=$(query 'SELECT count(*) FROM matches') || fail "Cannot inspect the interrupted catalog."
    [[ $rows == 0 ]] || fail "The incomplete batch committed a match."
  fi
  check_setting

  # Age the real report(s) and a simulated incomplete cache to exercise the 24-hour sweep.
  staging="$DEADEYE_HOME/cache/.$key.bhc.blood-tmp-$$-1"
  printf 'incomplete' >"$staging"
  aged_jobs=("$DEADEYE_HOME/jobs/"*.json)
  touch -t 200001010000 "${aged_jobs[@]}" "$staging"
  run_batch retry 0
  for jf in "${aged_jobs[@]}"; do
    [[ ! -e "$jf" ]] || fail "Abandoned files were not reclaimed."
  done
  [[ ! -e "$staging" ]] || fail "Abandoned files were not reclaimed."
  [[ $(grep -c '^ready ' "$scratch/retry") == 1 && $(grep -c '^duplicate ' "$scratch/retry") == 1 ]] ||
    fail "The retry should import one match and identify its duplicate."
  [[ $(query 'PRAGMA integrity_check; PRAGMA foreign_key_check;') == ok ]] || fail "SQLite integrity check failed."
  [[ $(query 'SELECT digest FROM matches') == "$key" ]] || fail "The catalog and cache disagree."
  [[ $(stat -f '%i %z %m' "$cache") == "$cache_id" ]] || fail "The retry rewrote a reusable cache."
  [[ $(stat -f '%i %z %m %c %p' "$scratch/batch/"*.dem) == "$copies" ]] || fail "Recording metadata changed."
  for file in "$scratch/batch/first.dem" "$scratch/batch/renamed.dem"; do
    cmp -s "$source_file" "$file" || fail "An imported recording changed."
  done
  check_setting
  echo "Verified interrupted import ($phase library)."
done
[[ $(signature "$source_file" 2>/dev/null) == "$before" ]] || fail "The source changed."
echo "Passed writer lock, interrupted batch, cache reuse, duplicate, SQLite and source checks."
