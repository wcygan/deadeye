# Import and recovery

Choose or drop uncompressed CS2 `.dem` files or a folder. A recording must be finished and readable. If Deadeye reports a missing end, wait for the download or copy to finish. If the retry fails, get a fresh copy. A finalized recording can still contain part of a match. The [scoreboard](metrics.md) marks incomplete evidence.

Importing a renamed copy updates its location without creating a second match. The file date is the modification time, which may differ from the match date. Match files stay read-only. A cached replay can open without access to the original. Keep the demo for future cache rebuilds. See [library storage](storage.md) for backup and recovery steps.

Files that could not be imported stay listed at the top of the library with the reason. **Show** opens the list, where you can try each file again or show it in Finder. A file leaves the list once it is imported, or when you dismiss the list or quit Deadeye.

## What happens during an import

1. [The queue](../app/jobs.blood) runs up to four persistent copies of the executable as `--ingest-worker`. Each child reads one request at a time, with its own Bloodhound schema cache and reusable encoder buffer. The main process divides the available Blood task threads among the children. A single recording in a CLI batch can use the full pool. Each [worker](../worker/ingest.blood) opens a nonblocking read-only descriptor, checks for a regular file and maps it. The OS reclaims that mapping even if the child exits abruptly.
2. [Bloodhound](https://github.com/wcygan/bloodhound/tree/7c81bba306a2623f00f946efa74e04d62940cc0c/lib) checks the signature, file information and header. The worker records the reported game build and checks for valid playback ticks and duration. The game build alone cannot verify the version of a radar image.
3. The match key concatenates the byte length, XXH64 and WyHash. Each component is a fixed-width, 16-digit lowercase hexadecimal number. Both hashes use seed zero over all source bytes. This local fingerprint detects duplicate files. It offers no protection against hostile inputs. Renames, copies, parser upgrades and sampling changes leave the key unchanged. Locating or rebuilding checks the selected match key before parsing or writing any replay cache. A different recording can still be imported as a separate match.
4. The scanner orders files by decreasing size. A small batch starting on three or four idle workers keeps the two largest first. The queue can swap later files to reduce the estimated load on the busiest worker. Files of equal length wait for one another so a second copy can reuse the first cache. The CLI checks possible cache sizes once during [startup recovery](../worker/recovery.blood), including caches missing from the catalog. Only the first request of a given size can rely on an absent cache. Subsequent copies, changed lengths and worker restarts require a lookup by full key. If no cache has the matching length prefix and the worker has at least three threads, parsing can overlap the two hashes on the same mapping. Otherwise the worker checks the full fingerprint first. For a possible hit, the worker checks the [cache](#reusing-a-replay-cache) before starting a new parse. On a miss or explicit rebuild the worker calls `parse_match_cached_profiled_traced` with `DS_ALL` and four ticks per player sample. The library records rounds, players, kills, damage, bomb events, blinds, shots, grenades, fires, smokes, item events, chat, round economy and player snapshots. [The match model](../app/match.blood) calls Bloodhound for player statistics, the fifteenth dataset. The full shot dataset includes the information required by the lighter statistics path.
5. The worker reads initial round and bomb durations from sign-on convars. A zero in the report means the recording did not supply a usable setting. The sign-on values do not track later changes to server rules. Playback uses the match tick rate. See [playback](../app/playback.blood) for clock fallbacks.
6. An import requires at least one playable round. The worker derives a compact library row from the same summary used for the overview. Search text for player names has a 4,096-byte limit. The full cache retains the source strings. The worker rechecks the source metadata before publication. If a file moved or changed, retry once it is stable.
7. A window or CLI batch keeps one checked import connection. On macOS, the main process holds the writer lock while it [prepares a new library](storage.md#schema-upgrades) in write-ahead log (WAL) mode. Once the blank database passes its checks, CLI workers can parse recordings while the main process creates the schema. For an existing library, the main process finishes integrity checks, any upgrades and catalog loading before dispatch. Workers never open the catalog.

   After loading the catalog, the main process drains ready receipts, refills idle lanes and calls [`upsert_batch`](../app/library.blood) once per drain. SQLite supplies the affected match rows inside that transaction. A failed write or row validation rolls back the drain. The failed imports list and CLI report the catalog error for each affected file. After commit the main process applies the rows and refreshes the library view once.

### Reusing a replay cache

A cache can outlive its catalog row. The worker verifies the key, format, dataset mask, sampling interval and parser revision in the trailer before releasing the recording mapping. A stale trailer leaves the recording mapped for parsing. The worker keeps its file descriptor open until the body passes validation so it can remap the same file if necessary.

After the checksum succeeds, the worker gives `CacheView.from_mapping` the existing mapping and the length of the BHND payload. All offsets must stay within this boundary. The worker calls `decode_events()` to load the event tables, round economy and name dictionary. This leaves the snapshot columns empty. [The match summary](../app/match.blood) uses `snapshot_at` to find the last sample, the first observed live side for each player in a round and any missing names. It ignores missing identities and name indices. After extracting the catalog fields the worker closes the view.

When you open a recording for review, Deadeye checks the same trailer and checksum and decodes the full match. The replay loop uses the decoded match, its in-memory index and reusable frame buffers.

### Refreshing caches after an update

A new Deadeye or Bloodhound revision makes earlier caches unreadable. After launch, [a background lane](../app/refresh.blood) reads only the trailer of each cache and lists the ones from another version whose demo is still at its saved location. It rebuilds them one at a time in a separate worker, starting with the most recently reviewed match. The library heading shows how many recordings have been checked. The lane pauses between files during playback, imports, map downloads and loading. A cache you cleared stays cleared. Quitting stops the current file and the next launch continues with the remaining ones.

A rejected recording counts as a failure for that file and leaves the worker free to process the next one. Three consecutive worker or output storage failures stop the pass. The library heading shows failures separately from unchecked files. A catalog write failure also counts as a failed update. On relaunch, Deadeye scans for outdated caches again. Opening an outdated match before its turn rebuilds it immediately.

On an 18-core Apple M5 Max with a warm file cache, 163 outdated caches took under 20 seconds. The match details, order and reviews in the library did not change.

### Round boundary recovery

Deadeye checks round numbers, start and end order, freeze-end ticks and official ends. A final surrender with the corresponding winning side during freeze time can lack both the freeze end and official end. Deadeye preserves the missing ticks, the confirmed point and the partial flag. A final buy with no live interval contributes no combat events to the [player histories](metrics.md). This was the cause of the redundant retry on the seven-round recording in the [performance sample](performance.md#batch-import).

Other inconsistent boundaries still trigger one retry with `max_workers = 1` when the first extraction used a wider pool. The retry replaces the entire result, keeping rounds, economy and snapshots together. The profile counts this as `round_retry_count` and the trace shows the discarded attempt. Bloodhound can also scan the index sequentially, for example at width one or with at most 4,000,000 bytes after sign-on. That contributes to `sequential_scan_count`. The combined `fallback_sequential_count` counts each affected recording once.

An earlier comparison on 188 local pro recordings covered the 15 binary cache sections from one and 18 parser workers. It found three missing starts and one missing round in the parallel results. The single-segment retry restored all four. Six other recordings had different item-event order on simultaneous ticks. The compared event payloads were present in both runs. All 773 C4 item events in those six demos appeared in the same order with identical values. No other sections differed beyond the affected round and economy data. [Match verification](metrics.md) describes how to check scores and player histories.

## What survives an interruption

- A persistent child publishes compact progress in `jobs/<job>.json`, then a final status record before replying. Both stay below the recovery reader’s size limit even for large traces. The pipe carries the full catalog fields, verified key, timing data and worker spans. Standalone `--ingest` writes its full result to the job file. A broken worker pipe triggers one retry in a new child. Canceling an active job stops its child. Sibling lanes keep working. Canceling the whole queue also prevents pending jobs from starting.
- [Cache files](../worker/cache.blood) contain Bloodhound's binary match followed by a trailer binding Deadeye schema 2, the pinned parser commit, dataset mask, sampling interval, match key and timer settings. An XXH64 checksum covers the body and trailer. Deadeye checks both before decoding. Change the revision constant with the dependency pin and advance the schema when the derived content changes.
- A report or cache is written to a private sibling file, then renamed into place. The worker computes the checksum while writing the body, appends the checksum, checks source identity again and publishes the disposable cache before reporting success. Rename gives atomic visibility. A power loss can require a rebuild. The SQLite library retains full durability. The old file stays in place until the replacement is ready. A failed or canceled parse never edits the demo, database or notes. A late cancellation can leave a complete reusable cache without a library entry. Import the file again to recreate that row.
- [Cleanup](../worker/recovery.blood) removes a consumed report and matching unfinished staging files after that request. Startup recovery considers abandoned records older than 24 hours. Deleting a generated cache leaves the source demo and saved review state alone.

## Reproduce a worker check

Run from the repository root. Use a complete local demo. The test uses a temporary directory and prints timings in microseconds without printing player names or source paths.

```sh
BLOOD_NO_VERDICT_CACHE=1 \
DEADEYE_TEST_DEMO="$demo" \
blood test worker/ingest_tests.blood --release --show-output --timeout 60
```

The [tests](../worker/ingest_tests.blood) check a cold import, duplicate reuse without rewriting, explicit rebuilding, corruption and repair. They compare complete encoded match data before and after recovery. A separate single-worker Bloodhound parse checks all sections again, comparing only the ticks for non-C4 item events to allow simultaneous purchases to appear in any order. The default suite can also run without a demo. It checks invalid files, interrupted writes, cache invalidation, source changes, malformed reports, cleanup and boundary recovery.

To time the actual child process separately from the interface, use a new private directory. It will contain player names, source metadata and derived data. Keep it outside the repository.

```sh
scratch="$(mktemp -d)"
source_demo="$demo"
/usr/bin/time -l ./deadeye --ingest "$scratch" first "$source_demo"
/usr/bin/time -l ./deadeye --ingest "$scratch" second "$source_demo"
expected="$(plutil -extract key raw "$scratch/jobs/first.json")"
/usr/bin/time -l ./deadeye --rebuild "$scratch" refresh "$source_demo" "$expected"
```

The persistent-worker stress test also injects malformed input, cancellation, a blocked cache destination and a killed child. It uses disposable copies of the source.

```sh
DEADEYE_EXE="$binary" scripts/test-workers.sh "$demo"
```

## Worker measurements

See the [current batch measurements](performance.md#batch-import) for concurrent workers. The historical runs below used a separate process per file.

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
