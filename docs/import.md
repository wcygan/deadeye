# Import and recovery

Choose or drop uncompressed CS2 `.dem` files or a folder. A recording must be finished and readable. If Deadeye reports a missing end, wait for the download or copy to finish. If the retry fails, get a fresh copy. A finalized recording can still contain part of a match. The [scoreboard](metrics.md) marks incomplete evidence.

Importing a renamed copy updates its location without creating a second match. The file date is the modification time, which may differ from the match date. Match files stay read-only. A cached replay can open without access to the original. Keep the demo for future cache rebuilds. See [library storage](storage.md) for backup and recovery steps.

## What happens during an import

1. [The queue](../app/jobs.blood) starts a separate copy of the executable for one file. [The worker](../worker/ingest.blood) opens a nonblocking, read-only descriptor, verifies that it names a regular file and maps those bytes. It releases the mapping and descriptor on normal or error exits. The OS reclaims them if the process stops abruptly.
2. [Bloodhound](https://github.com/wcygan/bloodhound/tree/e3a8a9cf4f37d09999045bb850428c8c5d54157f/lib) checks the signature, file information and header. The worker records the reported game build and checks for valid playback ticks and duration. The game build alone cannot verify the version of a radar image.
3. The match key concatenates the byte length, XXH64 and WyHash. Each component is a fixed-width, 16-digit lowercase hexadecimal number. Both hashes use seed zero over all source bytes. This local fingerprint detects duplicate files. It offers no protection against hostile inputs. Renames, copies, parser upgrades and sampling changes leave the key unchanged. Locating or rebuilding checks the selected match key before parsing or writing any replay cache. A different recording can still be imported as a separate match.
4. An intact cache can supply the full match. On a miss or explicit rebuild, the worker calls `prepare_demo_par` and `parse_match` with `DS_ALL` and four ticks per player sample. The library records rounds, players, kills, damage, bomb events, blinds, shots, grenades, fires, smokes, item events, chat, round economy and player snapshots. [The match model](../app/match.blood) calls Bloodhound for player statistics, the fifteenth dataset. The full shot dataset includes the information required by the lighter statistics path.
5. The worker reads initial round and bomb durations from sign-on convars. A zero in the report means the recording did not supply a usable setting. The sign-on values do not track later changes to server rules. Playback uses the match tick rate. See [playback](../app/playback.blood) for clock fallbacks.
6. An import requires at least one playable round. The worker derives a compact library row from the same summary used for the overview. Search text for player names has a 4,096-byte limit. The full cache retains the source strings. The worker rechecks the source metadata before publication. If a file moved or changed, retry once it is stable.

### Round boundary recovery

At this pin, parallel extraction can miss a transition on a full-packet tick. Deadeye checks for missing or repeated round numbers, missing starts and freeze ends, and inconsistent tick order. It repeats a suspect extraction with Bloodhound's `parse_match_with_workers` and one worker. This keeps the entire match consistent, including team economy.

On 188 local pro recordings, a comparison of the 15 binary cache sections from one and 18 parser workers found three missing starts and one missing round in the parallel results. The single-segment retry restored all four. Six other recordings had different item-event order on simultaneous ticks. The compared event payloads were present in both runs. All 773 C4 item events in those six demos appeared in the same order with identical values. No other sections differed beyond the affected round and economy data. [Match verification](metrics.md) describes how to check scores and player histories.

## What survives an interruption

- A worker publishes progress as `jobs/<job>.json`. These percentages mark stages. The queue waits for a complete success report and a clean child exit before accepting a match. The worker has no database write path.
- [Cache files](../worker/cache.blood) contain Bloodhound's binary match followed by a trailer binding Deadeye schema 2, the pinned parser commit, dataset mask, sampling interval, match key and timer settings. An XXH64 checksum covers the body and trailer. Deadeye checks both before decoding. Change the revision constant with the dependency pin and advance the schema when the derived content changes.
- A report or cache is written to a private sibling file, then renamed into place. The cache uses an ordered flush. The old file stays in place until the replacement is ready. A failed or canceled parse never edits the demo, database or notes. A late cancellation can leave a complete reusable cache without a library entry. Import the file again to recreate that row.
- [Cleanup](../worker/recovery.blood) removes a consumed report and matching unfinished staging files after child exit. Startup recovery considers abandoned records older than 24 hours. Deleting a generated cache leaves the source demo and saved review state alone.

## Reproduce a worker check

Run from the repository root. Use a complete local demo. The test uses a temporary directory and prints timings in microseconds without printing player names or source paths.

```sh
BLOOD_NO_VERDICT_CACHE=1 \
DEADEYE_TEST_DEMO="$HOME/Downloads/match.dem" \
blood test worker/ingest_tests.blood --release --show-output --timeout 60
```

The [tests](../worker/ingest_tests.blood) check a cold import, duplicate reuse without rewriting, explicit rebuilding, corruption and repair. They compare complete encoded match data before and after recovery. A separate single-worker Bloodhound parse checks all sections again, comparing only the ticks for non-C4 item events to allow simultaneous purchases to appear in any order. The default suite can also run without a demo. It checks invalid files, interrupted writes, cache invalidation, source changes, malformed reports, cleanup and boundary recovery.

To time the actual child process separately from the interface, use a new private directory. It will contain player names, source metadata and derived data. Keep it outside the repository.

```sh
scratch="$(mktemp -d)"
source_demo="$HOME/Downloads/match.dem"
/usr/bin/time -l ./deadeye --ingest "$scratch" first "$source_demo"
/usr/bin/time -l ./deadeye --ingest "$scratch" second "$source_demo"
expected="$(plutil -extract key raw "$scratch/jobs/first.json")"
/usr/bin/time -l ./deadeye --rebuild "$scratch" refresh "$source_demo" "$expected"
```

## Worker measurements

Measurements used a separate Blood driver calling the same worker and cache functions on an 18-core Apple M5 Max with 128 GiB of memory, macOS 26.5.2, Blood 0.0.19 and `--opt 3 --lto thin`. A cold cache means the derived file did not exist. The OS page cache was left alone. These numbers exclude queue polling, SQLite, map loading and display.

| Operation | Median of 11 runs on one 230.25 MB Mirage demo |
| --- | ---: |
| Worker process, fresh parse, report and 39.31 MB cache | 121.71 ms |
| Second import, both fingerprints, cache validation, decode and summary | 70.79 ms |
| First verified full decode inside a new process | 33.55 ms |
| Peak worker resident size including the mapped source | 441.52 MB |
| Peak worker memory footprint reported separately by macOS | 209.55 MB |

The first run took 314 ms with no filesystem cache controls. The other ten fresh parses took 115–130 ms.

In a cancellation test, the worker stopped while staging the cache at 92%. Cleanup removed the partial file and report. A retry recovered all 30 rounds. Five consecutive tests also interrupted a forced rebuild before the rename. Each left the previous cache readable. A duplicate import reused it, and a later rebuild replaced it without changing the read-only source.

For a broader test, the driver launched a fresh process for each of 189 local demos. The input covered seven maps, 4,106 rounds and 20 matches longer than 24 rounds. All 189 completed. Every file reported game build 10955, so this run does not establish compatibility with other builds. The 65.98 GB of source files produced 10.95 GB of caches in total. Individual caches ranged from 29.77 to 110.50 MB.

| Cold import across 189 demos | Median | 95th percentile | Maximum |
| --- | ---: | ---: | ---: |
| Process elapsed time | 397.63 ms | 714.05 ms | 963.32 ms |
| Peak resident size including the mapped source | 631.47 MB | 935.51 MB | 1,203.08 MB |
| Peak memory footprint | 286.80 MB | 441.22 MB | 543.66 MB |

The measurements use decimal units and nearest-rank percentiles. Files were processed one at a time. Each cache was measured and removed before the next import.
