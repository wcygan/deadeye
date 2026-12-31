# Deadeye performance and replay checks

Deadeye uses a [release gate](../TESTING.md#performance-regression-checks) for local import, library updates and playback. It builds with `--opt 3 --lto thin` unless you supply a release executable with `DEADEYE_EXE`. Keep recordings, map files, screenshots, raw job receipts and library contents private. The numbers below are aggregates. Times vary with system load, display cadence, file residency and map complexity.

## Replay and library limits

The [foundations checks](../TESTING.md#foundations-checks) compare repeated playback within one process and library timings across releases. The limits below are regression thresholds. Historical measurements follow separately.

### Repeated replay in one process

The [replay soak](../scripts/soak.py) alternates between the first two rounds of one demo. Each cycle seeks in 2D, plays briefly, pauses, checks that 3D Follow opens at the same player and tick, then returns to Overview. The default skips three warmups and compares the medians of the first and last thirds of 12 measured cycles.

The run fails if resident memory grows by more than 128 MiB, or open file descriptors or threads increase by more than eight each. For each cycle it measures the 90th percentile of command response times and the whole cycle including view waits. The last median fails if it exceeds **both** twice the first median and the first median plus 50 ms for commands or 250 ms for whole cycles. Resource probes run outside the cycle timer.

This checks sustained growth and responsiveness on one map. A passing run cannot rule out leaks across map changes or very long sessions.

### Opening and updating populated libraries

The [performance gate](../scripts/perf_gate.py) tests 2,000 and 10,000 matches with one bookmark each. Each library combines one real cached recording with synthetic catalog rows. After one warmup, seven timed imports relink the cached recording. The gate checks database integrity and saved review state after each pass.

At each size, the median for opening the library and the median for updating the catalog each have a limit of the reference median plus the larger of 20% of that median or 2 ms. The reference files are `library-2000.json` and `library-10000.json`. These timings measure catalog work with a cache hit. Parsing thousands of recordings is a separate workload.

## Release checks

The [worker stress test](../scripts/test-workers.sh) passed with cancellation, failed cache writes, damaged and truncated inputs, duplicate and relocated recordings, and a child killed both during parsing and during a write. Removing the parent during a batch left both a new library and an existing one recoverable. The [offline walkthrough](../scripts/verify-review.py) passed four times at each of 1080 and 1440 points with networking denied. Each test selected a player and death, played the 320-tick lead-in, switched between radar, Follow and Eyes, saved a note, checked SQLite integrity and verified the saved position across two restarts.

### What changed

- Deadeye gives four isolated workers four parser threads each on the 18-core machine. Workers reuse the schema and encoder buffers. Full-file hashes overlap extraction on a known cache miss. The 48-character identity is unchanged. Each worker writes the replay while a task computes its checksum, then publishes it by atomic rename before returning success. This lets the other workers parse during I/O.
- A valid terminal surrender during freeze time caused the seven-round [retry](import.md#round-boundary-recovery). The parser reported missing end markers. Deadeye now preserves that absence and the partial flag. A bad boundary still gets a retry. The trace separates those retries from a sequential keyframe scan.
- The narrow match controls fit at 1080 points. Benchmarks use the visible scrubber in each view. **P** toggles the [performance overlay](#finding-a-hitch). It shows frame rate, p95, hitches, RSS and the timings for the most recent hitch.
- Experiments with extra page touches, unmapping the recording before validating a cache hit, a different live GPU queue and direct painting of round buttons did not improve repeated measurements consistently. A camera-cut depth experiment also changed rendered pixels. Those changes were removed.

### Bloodhound integration

The pinned GitHub revision includes [cached parser phase spans](https://github.com/wcygan/bloodhound/issues/23), [reusable encoding buffers](https://github.com/wcygan/bloodhound/issues/25), [mapped cache views](https://github.com/wcygan/bloodhound/issues/35), [per-segment allocation counters](https://github.com/wcygan/bloodhound/issues/36), [smaller parser scratch allocations](https://github.com/wcygan/bloodhound/issues/49), [event-only decoding](https://github.com/wcygan/bloodhound/issues/62) and [terminal surrender identification](https://github.com/wcygan/bloodhound/issues/69). The batch uses the cached profiled parser on every worker request that needs extraction.

Remaining requests cover [area control scratch buffers](https://github.com/wcygan/bloodhound/issues/71), [path output reuse](https://github.com/wcygan/bloodhound/issues/72), [trade event selection](https://github.com/wcygan/bloodhound/issues/73), [snapshot merge memory](https://github.com/wcygan/bloodhound/issues/74) and [numeric trace arguments](https://github.com/wcygan/bloodhound/issues/75). The current measurements use the published dependency without these proposals.

## Batch import

The **Baseline** and **Compare** columns below are consecutive release comparisons. Both passed `--require-targets` and the relative checks. The first used a separate recording pass as its reference. The second used the first comparison as its reference. The [test history](#load-sensitivity-and-interruptions) includes misses during the recording pass and under heavier load.

The warm batch contained 11 recordings, 2,273,512,946 bytes and 206 rounds. On the 18-core Apple M5 Max, each pass built a fresh library and caches from previously read inputs. The original reference was 522 ms, 4.35 GB/s, 2.64× wrapper tax and 611 MiB peak child RSS. The table compares an independent rerun of `08073ed` with two consecutive release gates on the same working tree at Bloodhound [`7c81bba`](https://github.com/wcygan/bloodhound/commit/7c81bba306a2623f00f946efa74e04d62940cc0c). All three series used one warmup and three timed passes. With three observations, p95 across runs is the highest value.

| Metric | Original rerun | Baseline | Compare |
| --- | ---: | ---: | ---: |
| Queue wall median / p95 | 439.45 / 459.85 ms | 232.26 / 232.49 ms | 230.53 / 232.86 ms |
| Median throughput | 5.17 GB/s | 9.79 GB/s | 9.86 GB/s |
| Median wrapper tax | 2.587× | 1.524× | 1.538× |
| Peak child RSS, median / highest | 618.5 / 619.9 MiB | 453.4 / 453.9 MiB | 453.8 / 476.4 MiB |
| Cache output / input | 0.166× | 0.166× | 0.166× |
| Schema cache hits / misses | 24 / 12 | 21 / 12 | 21 / 12 |
| Recordings with a sequential scan or retry | 1 | 0 | 0 |

All six timed imports met the wall time, throughput, wrapper tax and peak child memory targets. The largest wrapper tax was 1.544×. Median entry to catalog readiness was 233.06 ms and 231.37 ms. The workers used 2.97 and 2.95 CPU seconds per batch at the median.

The app records startup and the library open separately. On a new library the first worker requests can overlap SQLite setup, so these times cannot be added together. `wall_ns` begins when the queue accepts the files and ends after the catalog connection closes. `entry_to_ready_ns` also includes startup. Both end before exporting telemetry and reaping idle children. The profile reports the CPU family from a fixed vocabulary, available cores, task budget, active worker count and maximum child width. `total_child_cpu_ns` sums CPU time spent on the worker requests across all child threads. It excludes process launch, queue waits and final receipt publication. The wrapper ratio divides the sum of per-recording import times by the sum of reported parse times. For each recording the numerator includes the host round trip (`worker_request`) and the duration of the `catalog_update` shared by that group of receipts. This excludes any gap before the app drains the receipt. The trace preserves that gap. Each catalog update appears once before the corresponding requests in export order, with timestamps showing the actual execution order. It can increase as parsing gets faster. Overlapping workers make both sums different from wall time.

### Per-recording phase times

Each cell gives the median of the runs’ p50 and p95 values in milliseconds. The original persistent worker combined preparation, parsing and merging into one measurement. The current [worker](../worker/ingest.blood) separates them via `parse_match_cached_profiled_traced`. The scan runs inside preparation. Full-file hashing can overlap preparation and parsing. After unmapping the source, the worker computes the library summary alongside replay encoding. Player statistics run inside the summary. The checksum runs alongside the cache write. Adding all columns or percentiles would double count work.

| Phase | Original p50 / p95 | Baseline p50 / p95 | Compare p50 / p95 |
| --- | ---: | ---: | ---: |
| Child creation | 0 / 8.49  | 0.00 / 0.72 | 0.00 / 0.71 |
| Map input | 1.17 / 1.73  | 1.42 / 2.06 | 1.29 / 2.13 |
| Read-ahead submission | Unavailable  | 0.01 / 0.01 | 0.01 / 0.01 |
| Full-file fingerprint | 52.54 / 83.40  | 26.05 / 40.23 | 26.02 / 40.14 |
| Bloodhound preparation | Combined  | 9.02 / 17.68 | 10.95 / 18.91 |
| Keyframe scan | Combined  | 8.39 / 16.02 | 9.59 / 17.22 |
| Reported parse | 47.15 / 124.73 combined  | 55.68 / 85.72 | 55.31 / 84.11 |
| Merge | Combined  | 1.32 / 3.50 | 1.41 / 3.15 |
| Player statistics | Unavailable  | 0.21 / 0.34 | 0.21 / 0.35 |
| BHND encode | 4.53 / 12.37  | 3.94 / 10.59 | 4.24 / 8.91 |
| Replay write | 3.73 / 11.14  | 4.19 / 6.28 | 3.93 / 8.45 |
| Job publication | 0.93 / 4.79  | 1.02 / 1.42 | 1.02 / 1.23 |
| SQLite write | 2.66 / 13.09  | 1.27 / 1.89 | 1.26 / 2.68 |
| Unmap input | Unavailable | 1.41 / 2.65 | 1.42 / 2.61 |
| Match summary | Unavailable | 0.90 / 1.65 | 0.92 / 1.56 |

The original cache-write and SQLite times varied substantially from the initial reference (19.7 / 37.8 and 4.7 / 17.7 ms). Faster storage runs can reverse a small write-time difference. The current path writes a complete cache and a recovery receipt before replying. The main process upserts each group of ready rows in a single transaction. It validates SQLite’s result before commit and refreshes the visible catalog once after commit. A drain can contain just one row. Across the six passes the transaction counts were 11, 10, 11, 11, 11, 11. The persistent worker sends detailed timing over the pipe and writes a small recovery record. In a separate paired test this reduced staging output from 94.8 to 8.5 kB per batch. In a separate 10,000-row test, reusing a CLI connection reduced median SQLite write time from 13.6 to 1.8 ms. No durability setting changed on the catalog.

### Cached imports

[Bloodhound #63](https://github.com/wcygan/bloodhound/pull/63) lets a worker recover a catalog entry from events and a bounded snapshot view. The benchmark used the same 11 recordings, 376,595,488 BHND payload bytes and 3,029,150 snapshot rows in one four-thread worker. Each series excluded one warmup and timed three passes. Both decoders shared the same checked mapping. Full decode ran first, so the second decoder could benefit from warm pages.

| Per 11 hits | Full decode | Events and view |
| --- | ---: | ---: |
| Decoder p50 / p95 per hit | 4.92 / 7.83 ms | 0.41 / 0.68 ms |
| Median decoder time, summed per pass | 54.68 ms | 4.52 ms |
| Median summary time including player stats, summed per pass | 7.40 ms | 8.35 ms |
| Requested heap bytes for decode | 392,861,818 | 56,623,352 |

A repeat gave 59.64 and 4.84 ms for decoding. Both methods produced identical catalog fields on every input. In 11 separate paired reimports alternating original and relocated paths, `cache_restore_ns` fell from 12.42 / 31.94 to 4.24 / 8.27 ms per hit. This interval starts after the mapping and tag check and includes checksum verification, opening the view and decoding events. `match_summary_ns` covers roster reconstruction and statistics. The test checked file reuse, catalog integrity, favorites and review positions after every run.

### Scheduling, memory and file residency

- One persistent child with 18 task threads took about 398 ms in a worker-count comparison. Two with nine each took 271 ms. Three with six each took 256 ms with 1.72× wrapper tax. Four with four each took 257 ms with 1.62× tax. The four-child configuration bounded the previous 72-thread demand and kept child RSS below 500 MiB on the sample. The hit count dropped because the seven-round surrender no longer triggers an unnecessary [second extraction](import.md#round-boundary-recovery).
- A later test kept the two largest recordings first and reordered the others to balance total bytes. In 11 alternating pairs, the median time between the first and last workers finishing their final writes fell from 47 to 11 ms. Median / p95 wall time fell from 257.03 / 262.42 to 239.25 / 244.32 ms with 1.589× median tax. This helped three and four workers. Two workers kept the original order. Deferring the second largest file had raised peak memory on smaller batches.
- With 10,000 synthetic catalog rows and 10,000 unrelated cache filenames, reusing the startup directory scan reduced median / p95 wall time from 270.88 / 280.04 to 246.34 / 255.20 ms over nine pairs. Median tax fell from 1.847× to 1.684×. The placeholders measured directory size only. The 11 incoming files were real recordings, and each run verified the catalog and the existing review positions.
- On a new library the parent checks ownership, version and schema before sending any job. It can create the schema in parallel with parsing. In 11 alternating pairs this reduced median / p95 time from process entry to a ready catalog from 290.6 / 294.9 to 236.1 / 244.6 ms. Queue wall time changed from 231.6 / 233.7 to 235.3 / 243.7 ms, now including the overlap. In a second series of 15 pairs under load, the median ready time fell from 451.4 to 394.1 ms and queue time went from 394.3 to 393.2 ms. Both used WAL with full synchronization. Existing libraries still finish migration before starting workers.
- Apple read-ahead uses bounded 8 MiB requests when sparse page probes find a cold page. Fresh private copies took 526 / 538 ms before this change and 377 / 385 ms after it (batch median / p95). Immediately repeated reads took 254 / 261 and 252 / 262 ms. This test left system caches intact. Touching pages explicitly added work without a consistent wall-time gain.
- At widths 4 and 18, 331 segment spans covered the batch. The sum of requested heap bytes fell from 800,925,728 before [#51](https://github.com/wcygan/bloodhound/pull/51) to 743,832,560 after [#52](https://github.com/wcygan/bloodhound/pull/52) and 698,644,014 after [#55](https://github.com/wcygan/bloodhound/pull/55). The request count fell from 159,913 to 120,243. Peak decoder scratch fell from 324 to 292 KiB. The span totals exclude caller counters, which can overlap when the caller runs a segment. An empty segment can take zero clock ticks. The gate verifies span counts and allocation totals against the profile.
- After [#58](https://github.com/wcygan/bloodhound/pull/58), width 1 saved one allocation per input, from 43,764 requests to 43,753 across the 11 recordings. The change saved 1,261,656 requested bytes. Widths 4 and 18 retained the same counts. All 132 rebuilds at [#60](https://github.com/wcygan/bloodhound/pull/60) matched the original payloads.
- Forced rebuilds put a different load on one long-lived child. Processing the batch 16 times in a single four-thread child reached 608.7 MiB peak RSS including the mapping. The 500 MiB target applies to the ordinary four-child batch. The checkpoint matched all 132 reference BHND payloads in forced rebuilds at widths 1, 4 and 18 after excluding the revision stamp and checksum. These results cover the measured recordings only.

## Replay timing

On Macs with 8 GiB of memory or less, interactive review defers uploading map textures and geometry until you open 3D. This saves memory and disk reads on radar and overview, at the cost of a longer first switch to 3D. Explicit 3D loads still run asynchronously and reuse cached maps at the selected quality. Macs with more memory continue to preload maps. Scripted radar runs always skip this preload, so use an interactive session to measure its memory cost.

The [benchmark](../app/benchmark.blood) drives the visible scrubber at deterministic positions and verifies capture. It restores the opening moment for playback. First frame includes map loading and a completed full-surface readback. Each seek or playback step has separate cumulative times to submission and completion. Before the first 3D draw, an empty UI pass gives the renderer access to the composite queue. Its cost counts toward the first frame. The offscreen Metal renderer can submit the scene and UI composite to that same queue. This overlaps UI work with 3D rendering. Submission still includes waiting for the composite. A separate blit queues behind the composite and can run while the CPU returns from submission. Completion waits for the entire BGRA surface to reach CPU-readable storage. When the selected player loses a usable pose, both `--benchmark` and `--pace` can follow a different recorded player at the same tick. Eyes requires a living player. The profile records the number of these changes in `camera_subject_changes`. If no valid pose exists, the benchmark counts the seek as excluded and tries another position. Playback stops the measurement on a missing pose. Interactive review keeps the user’s selection.

The release gate uses 60 valid seeks and 60 playback steps at 1440 × 900 points with 1× and 2× backing. High 3D needs a working map pack. The 2D targets include readback, under 2 ms p95 for seeking and under 1.8 ms for playback. The High 3D target is under 4.5 ms p95 through playback submission. Report full completion alongside submission. In a live window, `--pace 120` counts 120 frames on which the playhead changed tick. A slow frame can cross several ticks and still count once. The frame ring also includes visual changes between ticks. Use measured elapsed time for throughput comparisons. Live `work_ns` measures CPU consumed on the UI thread, targeting under 1 ms p95 on radar and under 3.5 ms in 3D. Wall time includes scheduling and waits for presentation. A submitted frame gives no guarantee about physical scanout.

### Apple M2 baseline at 60 Hz

The M2 had 10 GPU cores and 8 GiB of unified memory. Both builds used Blood 0.0.25 with `--opt 3 --lto thin`. Each pass launched a 1440 × 900 window once per map and view across seven maps, using `--player 1 --death 1 --pace 120` for radar, High Follow and High Eyes.

At `e3de640`, the fixed 16.6 ms threshold flagged 1,474 of 2,544 intervals. Applying the [live cadence rule](#finding-a-hitch) to **the same intervals** left five above 25 ms, all on Cache. The first measured Follow frame took 699 ms, including 587 ms of Metal scene work.

A fresh set of 21 launches with the corrected counter recorded two hitches in 2,544 intervals and zero failed submissions. These single runs cannot distinguish a speedup from variation between launches. Eyes averaged 58.05 submissions/s on Ancient and 57.77 on Inferno. Their respective scene GPU p95 times of 15.58 and 16.06 ms left little room in a 16.67 ms period. These measurements stop at submission and cannot confirm what reached the display.

Separate, matched interactive sessions measured physical footprint on paused radar and the wait to switch to 3D. Deferring uploads saved over 2 GiB on both maps and shifted about three seconds of work to the first 3D request.

| Map | Radar with preload | Radar with deferral | First 3D with preload | First 3D with deferral | Return to 3D with deferral |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cache | 2,577 MiB | 229 MiB | 644 ms | 3,288 ms | 78 ms |
| Inferno | 2,790 MiB | 227 MiB | 208 ms | 3,149 ms | 88 ms |

### Replay measurements

The original v2 benchmark failed at the first seek because it addressed an obsolete timeline widget. The corrected benchmark drives the actual 2D and 3D scrubbers. Both passing comparisons used the same cached 24-round recording with the first player and first death selected. Each table reports medians across three measured runs after one warmup. First frame and ready are elapsed milliseconds. Other latency columns show p50 / p95 in milliseconds. Hitches and drops are totals.

| Offscreen view | Gate | First frame | Seek submit | Seek complete | Play submit | Play complete | Hitches | Drops |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Radar 2D 1× | Baseline | 86.78 | 0.86 / 1.18 | 0.89 / 1.21 | 0.58 / 0.64 | 0.61 / 0.68 | 0 | 0 |
| Radar 2D 1× | Compare | 82.65 | 0.81 / 1.20 | 0.85 / 1.23 | 0.58 / 0.64 | 0.61 / 0.67 | 0 | 0 |
| Radar 2D 2× | Baseline | 83.29 | 1.45 / 1.87 | 1.57 / 1.98 | 1.19 / 1.24 | 1.31 / 1.36 | 0 | 0 |
| Radar 2D 2× | Compare | 83.26 | 1.45 / 1.74 | 1.56 / 1.85 | 1.19 / 1.22 | 1.31 / 1.34 | 0 | 0 |
| Follow 1× | Baseline | 251.74 | 2.29 / 3.89 | 2.29 / 3.90 | 1.02 / 1.06 | 1.02 / 1.06 | 0 | 0 |
| Follow 1× | Compare | 247.01 | 2.28 / 3.89 | 2.28 / 3.89 | 1.03 / 1.08 | 1.03 / 1.08 | 0 | 0 |
| Follow 2× | Baseline | 246.19 | 3.27 / 4.88 | 3.30 / 4.92 | 1.95 / 2.03 | 1.99 / 2.06 | 0 | 0 |
| Follow 2× | Compare | 239.05 | 3.21 / 4.71 | 3.24 / 4.74 | 1.96 / 2.02 | 1.99 / 2.05 | 0 | 0 |
| Eyes 1× | Baseline | 260.63 | 2.39 / 4.00 | 2.40 / 4.00 | 0.96 / 1.03 | 0.96 / 1.03 | 0 | 0 |
| Eyes 1× | Compare | 254.91 | 2.38 / 3.61 | 2.39 / 3.62 | 0.96 / 1.04 | 0.96 / 1.04 | 0 | 0 |
| Eyes 2× | Baseline | 257.18 | 3.39 / 4.93 | 3.43 / 4.93 | 1.85 / 2.02 | 1.88 / 2.04 | 0 | 0 |
| Eyes 2× | Compare | 254.56 | 3.34 / 4.62 | 3.37 / 4.64 | 1.84 / 1.99 | 1.87 / 2.02 | 0 | 0 |

The live window had a 2624 × 1644 backing surface on the available display. Each run advanced 120 ticks at 64 Hz. Ready includes activating the window and starting the playback clock.

| Live view | Gate | First frame | Ready | UI thread CPU | Frame interval | Hitches | Drops |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Radar 2D | Baseline | 178.59 | 198.53 | 0.20 / 0.31 | 8.33 / 8.46 | 0 | 0 |
| Radar 2D | Compare | 177.76 | 194.64 | 0.21 / 0.32 | 8.33 / 8.43 | 0 | 0 |
| Follow | Baseline | 333.78 | 353.96 | 0.38 / 0.50 | 8.32 / 8.47 | 0 | 0 |
| Follow | Compare | 347.15 | 366.64 | 0.43 / 0.55 | 8.32 / 8.49 | 0 | 0 |
| Eyes | Baseline | 338.22 | 360.64 | 0.39 / 0.49 | 8.33 / 8.47 | 0 | 0 |
| Eyes | Compare | 338.50 | 356.39 | 0.37 / 0.49 | 8.33 / 8.47 | 0 | 0 |

**Both comparisons passed the absolute targets and the relative checks.** Across all 54 timed replay runs, the gate recorded zero hitches and drops. Live radar CPU time was 0.307 and 0.318 ms p95. The limit is 1 ms. Earlier repeats on the same machine exceeded the relative limits on radar playback, live radar CPU time and Follow memory.

The UI thread made zero Blood heap requests during the 2,160 measured offscreen playback steps. Seeks still grew buffers. In the live windows, 42 of 4,108 frames requested memory. Each radar run made five requests totaling 480 bytes. Each Follow or Eyes run made four totaling 416 bytes. The zero-allocation tests cover the warmed review, frame ring, effect updates and HUD.

A pause can redraw the same tick without advancing the recording. When live playback stops early, the CLI can still export the samples it collected. The [gate](../TESTING.md#performance-regression-checks) validates those files separately and fails the run. A forced 1.15-second stall in each of four trials per view produced 12 interrupted profiles. All were rejected as incomplete.

### Load sensitivity and interruptions

The recording pass immediately preceding the two passing comparisons imported the batch in 230.87 ms. It had zero hitches and drops but missed both Retina radar latency targets at 2.61 ms p95 seek and 2.14 ms p95 playback.

An earlier quiet comparison before interruption reporting took 221.41 ms at 10.27 GB/s with 1.523× wrapper tax. Across that pair of gates, live radar CPU time varied from 1.010 to 0.982 ms p95. The comparison passed. The recording pass narrowly missed 1 ms.

The tables above use the final source under light load. In a separate pair with moderate and variable contention, the two batches took 242.92 and 241.57 ms at the median. Six 3D seeks exceeded 10 ms across the 54 timed replay runs. A pair with heavier concurrent CPU workloads averaged 15.7 of 18 cores busy across all processes, including Deadeye. It failed the absolute and relative checks. Median / p95 import wall time was 402.26 / 429.93 ms and 378.69 / 408.36 ms. Median wrapper tax stayed at 1.509× and 1.494×. The two runs recorded 29 seek hitches and 13 offscreen playback hitches in total. The live windows had zero hitches and no run dropped a frame. Both pairs used the same thresholds.

In a separate long run, live Eyes hit a 17–20 ms frame after the camera switched players near an elimination. This occurred on all three 600-tick passes. The shorter test ends before this transition. A Metal diagnostic also observed a wait over one second for a drawable during a different live run. The playback clock pauses after a gap of that length. A paused redraw now keeps the original tick and cannot complete a measurement.

### Opening a review

Cache verification and decoding start as soon as the catalog and preferences identify an existing recording. Window creation, map images, spatial loading and review indexing can overlap. In a separate test with seven alternating pairs, deferring the full pack inventory to Settings and the missing-map screen reduced Retina radar startup from 102.38 to 83.34 ms and peak RSS from 219.9 to 190.0 MiB. The renderer validates the packs it opens. The window processes pending activation events before entering playback. Skipping that step during testing introduced a 23 ms gap near the start of every live run.

In the trace, `first_frame` covers process entry through the first complete offscreen readback or the first live submission. `review_load` includes three parallel jobs. The recording job verifies the complete cache before `bhc_decode` and then builds the playback index. `radar_load` and `spatial_load` read the map data. `map_validate` waits for all three. `review_install` brings the result into the window. For High 3D, `world_prepare` also covers loading map geometry, preparing materials and uploading resources. These costs belong to startup and are separate from timed seeks and playback.

An earlier M5 Max build overlapped shared asset decoding with map uploads, closed the large viewmodel mapping before decoding the smaller packs in parallel and flushed copied staging data at 8 MiB. In nine alternating pairs this reduced median time to the first Retina frame from 258.7 to 226.4 ms in Follow and 270.4 to 234.1 ms in Eyes. Peak RSS in Eyes fell from 549.1 to 514.8 MiB. The same playback submissions took 1.97 and 1.98 ms p95 in Follow, and 1.94 ms in both Eyes runs.

### Profile Metal startup

Use a release build and an isolated library containing a cached match and its full map and shared packs. Set `test_library` to that copy and `match_key` to the local key you want to test. Run once per fresh process. Keep raw stderr private and outside Git and the performance gate. Leave this diagnostic off for timed comparisons.

```sh
scratch="$(mktemp -d)" &&
  DEADEYE_HOME="${test_library:?}" DEADEYE_METAL_UPLOADS=1 ./deadeye \
    --match "${match_key:?}" --page world --camera follow --quality high \
    --benchmark 1 --profile-json >"$scratch/profile.json" 2>"$scratch/uploads.log" &&
  python3 scripts/metal_uploads.py "$scratch/uploads.log"
```

[The summary](../scripts/metal_uploads.py) checks both upload scopes and completed Metal commands. `map` covers geometry and textures. `other` includes scene tables, shared resources and intervening CPU work. `map.source.read_staging_peak_bytes` measures only the buffers allocated for [direct map reads](perspective.md#loading-a-map). Their reuse in `other` counts toward `other.source.copy_ns`, with waits reported separately in `other.host.reuse_wait_ns`. Copies larger than one 16 MiB slot use extra memory outside that peak.

A new process starts without a resident map. Its file pages, shader archive and metadata may still be warm. Compare `sidecar_hit` with `sidecar_miss` in `stages_ns` and record cache state with each run.

Use `frame_summary.first_frame_ns` in the profile for end-to-end timing. Collider construction, shared asset decoding, map preparation and GPU transfers can overlap. Some stages contain others. Do not add stage durations or treat summed GPU command times as wall time. Device allocations and physical footprint also overlap. The start and end samples can miss a peak. RSS includes resident file mappings, so check system memory pressure and changes in swap alongside process footprint before attributing a delay to low memory.

### Import during playback

Run `--pace 120 --during-import "$folder" --profile-json --trace "$trace"` against a library with an existing review. On the UI thread, both `work_ns` and host time include handling requests and incoming jobs. The `event_pump` trace span contains the catalog update for each completed group. `sqlite_commit` spans the whole transaction, including the nested `catalog_load`. The profile’s `sqlite_commit_ns` includes executing the upserts with `RETURNING` and subtracts the time to decode and validate those rows. `catalog_update` also includes applying the changed rows and refreshing the view. A completed concurrent import reports elapsed time from enqueue to the last catalog update. Isolated playback and incomplete batches report zero import duration and throughput.

With one cached recording, ten fresh imports and 10,000 unrelated fixture entries, rebuilding the whole catalog took 103.08 / 110.96 ms per batch across seven alternating pairs. Returning the affected rows from each upsert reduced total catalog updates to 35.86 / 41.67 ms (median / p95). Radar playback had 15 hitches with full reloads and zero with the incremental refresh. Both had zero drops. The median longest foreground job interval fell from 18.75 to 11.75 ms. In a separate seven-pair test, skipping redundant sorting when all 11 matches were unchanged reduced catalog updates from 17.73 to 7.72 ms at the median. Every run checked saved review data and SQLite integrity.

### Finding a hitch

Press **P** in replay or launch with `--perf-hud`. [The HUD](../app/perf_hud.blood) refreshes cadence and resident memory every quarter second and updates immediately on a hitch. It uses up to 120 recent presented intervals since the last pause.

**Host** covers the work from the start of a live frame through submission, including waits. A presentation interval may be longer. **CPU** measures CPU time on the UI thread. **3D GPU** appears when the device supplied a scene duration. These three durations overlap. **Jobs** covers requests and worker results before advancing the clock. Tick, UI, draw and wait cover the subsequent work. Draw includes submission, which can block for a drawable. Fog and smoke are nested within other work. A dash means no positive sample. The HUD reports short durations in microseconds.

[The telemetry ring](../app/telemetry.blood) holds 512 frame samples and the latest 32 hitches. For `--benchmark` and `--pace` profiles, Deadeye reserves space before drawing for frames evicted from the ring. Every measured frame contributes to the percentiles and the exported trace. Live runs reserve eight samples per requested tick, with a minimum of 512 slots. A run that exceeds this capacity fails without exporting a partial profile. The [long gate](../TESTING.md) uses `--soak` to check 600 seeks, 600 playback steps and 600 live tick advances per view.

A live hitch means the longer of host wall time and the interval between UI submissions exceeded **1.5 times the scheduled frame period**. This midpoint between one and two periods allows ordinary scheduling jitter. At 60 Hz the threshold is about 25 ms. At 120 Hz it is about 12.5 ms. The HUD and `--pace` use the same rule. The scheduler selects its period from the screen’s maximum frame rate at launch. Actual refresh and physical scanout can differ. A drop counts a failed submission. Zero drops alone cannot establish smooth playback.

Live profiles record the target in `replay.target_period_ns`. Record a fresh live baseline when moving from the old fixed 16.6 ms threshold or changing the target period. The comparison still checks raw p95 intervals. A long run of slightly slow frames can miss the target without crossing the hitch threshold. Offscreen playback keeps the 16.6 ms limit. The seek limit remains 10 ms.

The profile separates `seek_heap` and `playback_heap`. Each includes the number of samples, samples with a heap request, total requests, total requested bytes and single-sample maxima. The `heap_allocs` and `heap_bytes` arguments on each seek or frame cover the same UI thread interval as CPU time. They count Blood heap requests, including buffer growth. Native allocations, worker threads, GPU memory and profile serialization are outside these counts. Process RSS and GPU allocation totals are separate measurements.

On Metal the trace uses hardware timestamps for the 3D scene on `deadeye.gpu` and the UI and readback on `deadeye.composite`. These commands can overlap. In an offscreen frame on a shared queue, `world_wait_ns` covers binding the pending texture and `gpu_encode_ns` includes the remaining wait for both commands. In a live window only world completion is available. Waiting for the other commands would change the workload. `gpu_device_ns` covers the world, `ui_device_ns` the offscreen composite and `readback_device_ns` the transfer. These intervals can overlap CPU activity. Visibility and smoke are nested costs. On offscreen frames, `after_readback_ns` measures the time from the GPU transfer ending until the CPU returns from the readback. This can include a wait for the UI completion callback. It overlaps the CPU intervals and cannot identify a scheduling cause on its own. The ring also records the Metal device’s current allocation in MiB and the fraction of tested batches culled by hierarchical depth. A pass without eligible batches has no culling sample.

An extra High run with active smoke and X-ray measured Follow / Eyes p95 smoke work of 0.29 / 0.21 µs and visibility work of 1.79 / 1.96 µs. The GPU rejected 78% / 81% of tested batches. The radar sight layer used 74 µs p95. These numbers cover the measured view and effects. They do not estimate worst-case cost for another map.

### Profile Metal passes

For one 3D run on a Mac with stage timestamp support, use a populated, isolated test library. Keep stderr private. This diagnostic adds overhead, so leave it off for the normal performance gate.

```sh
DEADEYE_HOME="${test_library:?}" DEADEYE_METAL_PASSES=1 ./deadeye --page world \
  --camera eyes --quality high --benchmark 60 2>"${scratch:?}/metal.log" &&
  python3 scripts/metal_passes.py "$scratch/metal.log" --expect 121 --last 60
```

The [summary](../scripts/metal_passes.py) validates one stream of consecutive world frames starting at 1. Here the opening frame and 60 seeks precede the last 60 playback frames. For `--pace`, use the profile’s `frame_summary.frames_recorded` for `--last` because one tick can have several visual updates. Omit `--expect` when the total is unknown.

The JSON reports p50 and p95 in nanoseconds. Each stage sums repeated executions within a frame and contributes zero when absent. `active_frames` counts frames containing that stage. `span` runs from the earliest stage start to the last end. `covered` counts each occupied interval once. `overlap` is the excess from summing concurrent stages. Compare these with the whole scene command’s `gpu` duration.

### Check Hi-Z depth reduction

On macOS 15+ with Metal 3, run the [standalone GPU test](../scripts/test-hiz.m) from the repository root. It compiles the production `hiz_spd_top` shader and checks every mip 0 pixel against a scalar CPU minimum. The inputs cover ascending, descending and seeded random Depth32Float values at sizes from single-pixel strips to 1440×900 and odd rectangles.

The test also runs `cull_and_encode_icb_cut` on a synthetic scene with a wall and a gap. It reuses the same indirect command buffer across passes and checks rendered pixels. A costly detail omitted from the temporary depth pass must reappear through the gap when the full scene is drawn.

```sh
work="$(mktemp -d)" && xcrun clang -O2 -fobjc-arc -mmacosx-version-min=15.0 \
  -framework Foundation -framework Metal scripts/test-hiz.m -o "$work/test-hiz" && "$work/test-hiz"
```

### Check map blending

The [standalone blend test](../scripts/test-blend.m) compares the production Metal shader with a control that always shades the surface. It checks all four `RGBA16Float` channels for two materials under alpha and additive blending at 1× and 4× MSAA. Negative and zero alpha must preserve the destination. Positive alpha, including `1/4096`, must match the fully shaded control.

## Earlier release measurements

The following sections preserve prior checks with other fixtures, renderers and timing boundaries. Use the current gate for comparisons with this build.

Deadeye 0.1.0 on an 18-core Apple M5 Max with 128 GiB of RAM, macOS 26.5.2 and Blood 0.0.19. The native arm64 build used `--opt 3 --lto thin`, Metal, local radar artwork and AWPy 2000951 spatial files. These are observations on this Mac. A different GPU, storage device, game build or recording can change the result.

## From a local file to playback

The representative match was a 235,594,566-byte, 15-round Mirage recording at 64 Hz. Deadeye sampled players every four ticks and kept event ticks exact. The test opened the first listed player’s first death five seconds early. Each row started a new process. The first row included import into an empty application library. The other three reused the binary cache.

| View | First frame | Seek median | Seek p95 | Playback step p95 | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| New library, 2D at 1440 × 900 | 448.2 ms | 2.34 ms | 2.79 ms | 2.22 ms | 442 MiB |
| Cached 2D at 1440 × 900 | 174.4 ms | 2.36 ms | 2.61 ms | 2.12 ms | 175 MiB |
| Cached 2D at 2880 × 1800 pixels, 2× backing | 172.0 ms | 6.41 ms | 7.06 ms | 6.77 ms | 216 MiB |
| Cached 3D Follow at 1440 × 900 | 171.7 ms | 3.74 ms | 4.17 ms | 3.64 ms | 181 MiB |

The table shows the packaged build with clickable player names. Three earlier runs on this recording took 327–386 ms for the first import and 126–132 ms to reopen. The prior run measured 2.18 ms at p95 for cached 2D seeking. The runs left the OS filesystem and shader caches alone, so they do not isolate the cost of the interface changes. See [worker measurements](import.md#worker-measurements) for parser-only timings over 189 recordings, including one outside the folder below.

**Timing boundaries.** [The benchmark](../app/benchmark.blood) starts at entry to the application and stops the first-frame timer after a successful GPU pixel readback. It includes opening the library, parsing when needed, reading the cache, loading and checking the map, constructing the scene and completing a frame. It excludes finding a file in the picker, OS launch time before entry and physical display latency. A missing replay or required view fails the measurement.

Each historical seek run sent 300 pointer down/up pairs to the displayed round timeline at deterministic nonsequential positions. The elapsed time includes rebuilding state, updating overlays, composing the full UI, submitting the frame and reading the pixels. For cached 2D at 1440 × 900, the p95 times to state update, submission and readback were 0.296, 1.867 and 2.608 ms respectively. These are cumulative measurements. All four runs met the 100 ms seek target.

The playback run restores the starting moment and advances the playhead at simulated 60 Hz for 300 changes. Times include GPU readback and exclude deliberate waiting. Percentiles use nearest rank. The reported median is the lower middle observation for even sample sizes.

## Visible window

A separate run used normal 1× speed in an unobstructed window. The display loop recorded times between changed-tick submissions and the work from clock update to submission.

| View | Intervals | Changed frames submitted per second | Interval p50 | Interval p95 | Longest interval | Work p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 2D | 360 | 64.0 | 16.62 ms | 17.18 ms | 18.21 ms | 0.60 ms |
| 3D Follow | 360 | 64.1 | 16.57 ms | 17.25 ms | 17.67 ms | 2.05 ms |
| 2D while importing | 480 | 64.0 | 16.60 ms | 17.43 ms | 21.47 ms | 0.62 ms |

All 480 intervals overlapped a pending import queue. Twenty new recordings finished during that run. Three earlier trials added 18, 19 and 19. Visible 2D and 3D reached 237 and 229 MiB peak resident size. The concurrent run reached 885 MiB including the importer. The process maximum reported by macOS does not sum simultaneous GPU, parent and worker memory.

At normal speed, the 64 Hz replay clock produces one changed tick every 15.625 ms on average. The finite measurement window and submission jitter account for the 64.1 reading. The average exceeded the 60 FPS target and some intervals exceeded 16.67 ms. These counters cannot tell how many distinct images reached the panel or whether every refresh met its deadline.

## Realistic 3D (Metal 3)

**Baseline `deadeye-m3-v6.metallib` pass.** Measured on the same Apple M5 Max (`--opt 3 --lto thin`, `deadeye-m3-v6.metallib` + `.m3bin` warm) using `NADESPK` v5 map packs (`de_mirage.pack` at `407 MB` and worst-case `de_inferno.pack` at `1.92 GB`). Zero-copy `mmap` uploads (`begin_upload`/`end_upload`), FP16 PBR/lightmap/fog/GTAO/bloom shaders with FP32 Hable/LUT post, dense-map GPU Hi-Z occlusion culling (`batches >= 4000`), `max_tex_dim=1024` Low/Medium capping, lazy `smoke_collider` and `pov-v1.pack` loading, and O(log N) event scans are all active.

**Offscreen `--benchmark 60 --page world --retina` (`2880 × 1800` physical pixels; `submit` includes UI present, `complete` includes full `read_pixels`):**

| Map and resolution | Quality | Warm first frame | Seek submit p50 / p95 (max) | Playback submit p50 / p95 | Playback complete p50 / p95 | Peak RSS | Peak footprint |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mirage `2880 × 1800` | High | 326.5 ms | 4.17 / 6.85 ms (8.20) | 3.47 / 4.48 ms | 8.10 / 8.90 ms | 0.69 GiB | 1.67 GiB |
| Mirage `2880 × 1800` | Ultra | 323.4 ms | 4.09 / 5.11 ms (6.89) | 3.86 / 4.27 ms | 8.26 / 9.00 ms | 0.69 GiB | 1.86 GiB |
| Inferno `2880 × 1800` | Low | 435.5 ms | 5.82 / 8.48 ms (17.66) | 4.60 / 5.25 ms | 9.21 / 10.36 ms | 0.81 GiB | 2.83 GiB |
| Inferno `2880 × 1800` | Medium | 479.7 ms | 5.93 / 8.88 ms (17.43) | 4.71 / 5.48 ms | 9.35 / 10.19 ms | 0.81 GiB | 3.34 GiB |
| Inferno `2880 × 1800` | High | 475.1 ms | 6.13 / 9.11 ms (16.40) | 4.89 / 5.50 ms | 9.43 / 10.05 ms | 0.82 GiB | 3.60 GiB |
| Inferno `2880 × 1800` | Ultra | 469.5 ms | 6.55 / 9.42 ms (17.65) | 5.31 / 6.21 ms | 9.98 / 11.01 ms | 0.81 GiB | 4.26 GiB |

**Live `--pace 90` in a `1440 × 900` Retina window (64 Hz CS2 playback, async `begin_world3d`/`finish_world3d` UI overlap):**

| Map and quality | `tick_to_submit` p50 / p95 (max) | Peak RSS | Peak footprint |
| --- | ---: | ---: | ---: |
| Mirage High | 5.21 / 7.80 ms (8.51) | 0.83 GiB | 1.64 GiB |
| Inferno High | 8.28 / 10.55 ms (12.26) | 0.93 GiB | 3.24 GiB |
| Inferno Ultra | 7.99 / 10.49 ms (12.97) | 0.93 GiB | 3.54 GiB |

All tiers held full 64 Hz playback cleanly with max frame times under `13.0 ms`. Compared to earlier non-zero-copy builds, zero-copy `mmap` uploads cut Inferno Peak RSS by **57–61%** (`2.34 → 0.93 GiB` live, `2.25 → 0.81–0.82 GiB` offscreen), Low/Medium `max_tex_dim=1024` trimmed Inferno Low footprint to `2.83 GiB`, warm `.m3bin` progressive mip-2→0 load reached `109 ms` on `de_mirage.pack`, and switching between maps in the 3-entry VRAM LRU cache took **`0.28 ms`** (`280 µs`).

**Parallel 4-worker `--import` throughput:** Across 10 local pro demos spanning 7 maps (`3,329.09 MB` total), the 4-worker pool completed in **`1.764 s`** — **`1,887.8 MB/s`** (`5.67 demos/s`, `176.4 ms/demo`).

### Interactive 3D Speed-Limit Pass (Dust II & Mirage)

Root-cause profiling of the interactive window path (vs. scripted `--capture`/`--benchmark`/`--pace`) identified and eliminated:
- **Interactive-only `step_streaming` slideshow (`84–261 ms/frame`):** `main.blood` now uploads full mip-0 textures upfront in a single zero-copy batch (`progressive = false`), and `step_streaming` no longer opens/maps/syncs/`munmap`s 1–2 GiB packs via `begin_upload`/`end_upload` on every frame or performs `O(N²)` pending-queue copies.
- **UI-thread blocking on 3D open:** First-time map preparation (`prepare_cached`) now runs on a dedicated background `world3d_work` lane while showing a graphite `"Loading 3D map…"` state. Maps already in the 3-entry VRAM LRU cache reactivate immediately on the main thread (`~2.0 ms`).
- **260 MiB `shared/viewmodel.pack` Frame-1 stall:** Replaced full-pack Postcard decoding with zero-copy `ViewModelIndex.scan`, a disk-cached `vmidx-<hash>.bin` sidecar, and per-weapon targeted decoding (`decode_skinned_at` / `decode_clips_at`).
- **Repeated shared-asset uploads:** Added a persistent `DEYE_M3_SHARED_TEX_FLAG` (`0x80000000u`) texture namespace (Metal 3 & Vulkan) and `SharedWorldAssets` caching in `WorldCache` so `players-v1.pack`, `effects.pack`, C4, `ViewModelIndex`, `pov-v1.pack`, and decoded weapons survive map and quality switches.
- **Redundant 4× MSAA depth DRAM traffic on `QUALITY_HIGH`:** Depth renders in `MTLStorageModeMemoryless` tile SRAM and hardware-resolves directly into 1× `hizDepth1x` (`MTLMultisampleDepthResolveFilterMax` when depth is needed after forward, `Min` for Hi-Z only).
- **Per-tick/per-frame linear scans & 64 Hz judder:** `app/audio.blood` binary-searches shots/blinds/bomb and caches sorted grenade throws/HE detonations; `app/smoke_sim.blood` caches sorted `HeDetonation` rows for `O(log N)` blast lookup; `app/playback.blood` + `app/review.blood` interpolate sub-ticks during live playback while keeping `Review.tick` exact.
- **Parallel P-core shader PSO compile:** `native/metal/m3_context.m` compiles the 69 PSOs across 4 disjoint `dispatch_group_async` groups on `QOS_CLASS_USER_INITIATED` with `@synchronized` binary archive writes; `scripts/package.sh` opportunistically precompiles `deadeye-m3.metallib` when Xcode's Metal Toolchain is installed.

| Metric | Before | After | Gain |
| --- | ---: | ---: | ---: |
| Dust II interactive `step_streaming(4)` | `8,448–11,301 ms` (`84–261 ms/frame`, 115 frames) | **0 ms** (disabled; single batch upload) | **Eliminated** |
| First-frame `shared/viewmodel.pack` load (warm) | `164 ms` (decodes all 64 weapons + gloves) | **`0.03 ms`** `vmidx` + **`1.52 ms`** `ak47` (`6.56 ms` cold scan) | **106× faster** |
| `de_mirage.pack` cold prepare | `~800 ms` | **`103 ms`** | **7.8× faster** |
| `de_mirage.pack` full prepare | `951 ms` | **`271 ms`** | **3.5× faster** |
| Dust II `2880 × 1800` High `playback_submit` p50 / p95 | `4.49 / 7.24 ms` | **`3.98 / 4.37 ms`** | **−40% p95** |
| Dust II `2880 × 1800` High `playback_complete` p50 / p95 | — | **`8.45 / 9.13 ms`** | — |
| Dust II Retina Follow / Eyes `--capture` (end-to-end) | `430–640 ms` | **`393–399 ms`** | — |
| Dust II live `--pace 120` (Follow / Eyes / X-ray) | — | **`63.1–64.0 FPS`** (`5.06–7.04 ms` med) | Full 64 Hz |
| UI-thread stall when opening uncached 3D map | Full synchronous freeze | **Non-blocking** (`world3d_work` lane) | Responsive UI |

### Metal 3 v9 GPU-Driven Pipeline & Animation Pass

Subsequent speed-limit and animation fixes upgraded the shader cache to `deadeye-m3-v9.metallib` (**69 PSOs**) with:
- **100% GPU-driven world rendering:** `MTLIndirectCommandBuffer` with a `WorldRes` fragment argument buffer (9 world textures + 3 samplers bound via `setFragmentBytes` + `useResources`) and 2-pass SPD Hi-Z occlusion culling (`hiz_spd_top` / `hiz_spd_tail`).
- **Leaner memory bandwidth:** Hardware MSAA depth resolve directly to `depth2d<float>` (eliminating the separate `resolvedDepth` pass), half-res 1× skybox drawn after opaque geometry, fused single-threadgroup exposure reduction, 3-dispatch 13-tap Karis/Jimenez bloom on `RG11B10Float`, and tightened dynamic shadow maps.
- **Compact lazy POV metadata:** `povfin-*.bin` v2 sidecar cache shrunk from `29 MB` (`povcat`) to **`4.2 KB`**, restoring lazy per-weapon `shoot`/`reload`/`lookat` clips from `shared/pov-v1.pack` on demand.
- **Smooth, stateless weapon animations:** `find_pov_weapon_timings` scans `data.snapshots` (memoized in `PovTimelineCache`) so POV switches and seeks never trigger spurious equip (`draw`) animations; viewmodels and third-person `ActorRig.eval_pose` evaluate continuously at `tick + subtick` with velocity (`vx`/`vy`/`vz`) interpolation and a lowered `0.005` subtick redraw threshold.

Measured on the same Apple M5 Max (`--opt 3 --lto thin`, `deadeye-m3-v9.metallib`):
- **Dust II `3832 × 2400` Retina High Follow (`--benchmark`):** `playback_submit` median **`4.78 ms`**, `seek_submit` median **`6.62 ms`** / p95 **`9.97 ms`**.
- **Dust II live `BLOOD_UI_METAL_TRACE=1 --pace 60` Eyes:** `n=119`, **`drops=0`**, `presented=115`, **`64.8` changed frames/sec**, `playback_interval` median **`16.67 ms`** / p95 **`16.80 ms`**.
- **Real-pack `render3d` suite (`11/11`):** `de_mirage.pack` cold prepare **`164 ms`**, warm `.m3bin` progressive **`143 ms`** (including lazy `ak47`/`awp` `draw`/`shoot`/`reload` clip verification).

## Full library and correctness

[The collection check](../scripts/verify-collection.sh) denied network access to Deadeye and its workers, imported 188 recordings totaling 65,736,057,477 bytes, checked SQLite integrity and reopened every recording in a fresh process. Each open selected the first player’s first death and required a completed 1080 × 700 radar frame. All 188 opened. They contained 4,084 rounds on seven maps, with 20 recordings longer than 24 rounds. All reported game build 10955. Other game builds need separate validation.

| Run | Folder import | Cached first frame p50 | p95 | Maximum |
| --- | ---: | ---: | ---: | ---: |
| Existing populated library | Already imported | 209.705 ms | 272.798 ms | 345.904 ms |
| New library, first pass | 75.86 s | 226.360 ms | 306.490 ms | 356.028 ms |
| New library, repeat with state checks | 86.81 s | 213.278 ms | 267.710 ms | 327.120 ms |
| Final packaged app with state checks | 66.68 s | 206.331 ms | 269.822 ms | 318.157 ms |

The derived cache files occupied 10,902,705,948 bytes, 16.6% of the input size. Peak resident sizes for the three imports were 1,156, 1,150 and 1,157 MiB. The state checks ran after the timing passes. No match in this set was marked partial. Partial and interrupted recordings are covered separately in [testing](../TESTING.md).

The 188 scores in starting CT/T order and round counts agreed with separately prepared AWPy round tables. Matching the two collections required three map-only directory aliases and two shortened organization names. The points come from counting the winning team in each reference round. This checks agreement between datasets, with no claim that they are independent official scores.

The optional `--states` pass uses [player histories](../app/match_tests.blood) and [replay assertions](../app/playback_tests.blood) to compare Deadeye with the cached Bloodhound data. It covered the following cases.

| Evidence | Count | Assertion |
| --- | ---: | --- |
| Player scoreboards | 1,880 | Kills and deaths agree with qualifying live events, including after side changes. |
| Eligible player samples | 85,911,361 | Team, health, armor, weapon, cash, angles, living positions and C4 ownership agree at the sample tick. |
| Deaths | 26,831 | The victim is alive one tick earlier and dead on the exact event. The feed changes at that tick. 20,067 occurred between samples. |
| Damage results | 108,305 | The last damage result per victim per tick agrees with the reconstructed health. |
| Bomb transitions | 14,036 | The last applicable event at a tick agrees with the reconstructed state. Explosions are checked at round end. |
| Smokes and fires | 27,425 and 20,953 | A valid area appears at its recorded start, never a tick early, and expires at the end tick when still in the round. |
| Flash effects | 42,414 | A living, sampled recipient has at least the recorded duration remaining at the event, allowing overlapping flashes. |

These checks apply to eligible events in the recorded rounds. They cannot recover absent server data or establish visual perception. Four recordings needed [single-worker boundary recovery](import.md#round-boundary-recovery).

## Where time goes

**Opening the replay.** Decoding the match, reading the radar and indexing spatial data can proceed independently. A comparison on five recordings used five opens per recording before and after running that work concurrently. Average first-frame times changed as follows.

| Recording | Serial | Concurrent |
| --- | ---: | ---: |
| Cache, 36 rounds | 246.2 ms | 202.5 ms |
| Anubis, 24 rounds | 183.2 ms | 160.4 ms |
| Inferno, 22 rounds | 193.8 ms | 157.6 ms |
| Mirage, 21 rounds | 159.4 ms | 149.3 ms |
| Nuke, 22 rounds | 154.6 ms | 156.4 ms |

Four improved, with a small regression on Nuke. The 15 paired Overview, radar and 3D captures were byte-identical. Position checks still run before display. An earlier full-library pass had a 499.6 ms p95. System load and filesystem caching also varied across full runs, so the five-recording comparison is more informative about this change.

**Analysis and memory.** A 24-round Nuke match exercised 11 modes at 1440 × 900 with 240 seeks and 240 playback changes each. Plain radar, Follow, sightlines, movement, openings, trades, smoke groups, death locations and kill positions stayed below 3 ms at p95 for seeks. Reachability took 3.52 ms and vision control 3.97 ms. The slowest p95 playback step was 3.38 ms. These times include readback.

| Seeks plus the same number of playback steps | Seek p95 | Playback p95 | Peak resident size | Peak footprint |
| ---: | ---: | ---: | ---: | ---: |
| 240 | 2.52 ms | 1.92 ms | 222.5 MiB | 505.3 MiB |
| 2,400 | 2.28 ms | 1.91 ms | 228.6 MiB | 513.0 MiB |
| 4,800 | 2.28 ms | 1.94 ms | 229.6 MiB | 513.7 MiB |

Each row used a separate process. macOS `/usr/bin/time -l` reports resident size and footprint as different measures. The larger run increased peak footprint by 0.7 MiB over the middle run. This is a growth check over 9,600 operations. It cannot rule out every leak. The review keeps one decoded match, an optional comparison and the requested layers. A frame reuses the match index and reads the relevant player group.

**Catalog.** The final release test loaded 10,000 synthetic matches from SQLite in 12.32 ms. Across 100 repetitions, p95 sorting was 0.66 ms, two-term filtering with sorting was 1.23 ms and saving a review cursor was 6.55 ms. Two earlier runs loaded the catalog in 13.25 and 15.72 ms, with p95 cursor saves at 10.66 and 14.58 ms. These timings exclude rendering. See [library tests](storage.md#verification) for other runs and memory costs.

**Spatial queries.** Across seven maps and 1,448 moments, per-map p95 values were 1.00–2.33 µs for a sightline, 124–144 µs for a 49-ray field of view, 61–84 µs for a route, 0.79–1.75 ms for vision control and 0.15–0.22 ms for reachability. See [spatial measurements](spatial.md#reference-measurements) and [3D render measurements](perspective.md#reference-measurements) for map details and outliers.

## Bloodhound core telemetry and feedback

Compare like-for-like release workloads. An earlier standalone Bloodhound parse reference was 11–13 GB/s. A Deadeye import includes the file mapping, duplicate detection, parsing, player statistics, a reusable replay cache and a catalog transaction. Keep the scope of the denominator explicit. Layer-2 analytical storage and DuckDB remain [planned](storage.md#planned-analytical-store-analyticsduckdb). Empty distributions indicate that the phase was unavailable or did not run.

Use Bloodhound’s existing schema cache, binary cache views, range readers and scratch APIs when they cover the task. Report missing primitives and measured engine costs through [Bloodhound feedback](../.agents/skills/bloodhound-feedback/SKILL.md). The performance work used [cached phase timings](https://github.com/wcygan/bloodhound/issues/23), [encoder reuse](https://github.com/wcygan/bloodhound/issues/25), [worker counters](https://github.com/wcygan/bloodhound/issues/36) and [decoder allocation reductions](https://github.com/wcygan/bloodhound/issues/49). Share aggregate inputs, hardware and timing boundaries. Keep user data, local paths, content keys and binary assets private.

## Repeat the checks

Follow [the build and test instructions](../TESTING.md#rendering-and-timing). Set `DEADEYE_EXE` to the optimized executable. Use a complete local match, the correct assets and a disposable library. A 3D run needs matching collision geometry.

```sh
scripts/measure.sh --world --death 1 --during-import "$folder" "$demo"
scripts/verify-collection.sh --first-death --states "$folder"
```

To repeat the longer run, import one complete match into a fresh library and select a player with a death.

```sh
export DEADEYE_HOME="$(mktemp -d)/library"
"$DEADEYE_EXE" --import "$demo"
for count in 240 2400 4800; do
  /usr/bin/time -l "$DEADEYE_EXE" --benchmark "$count" --player 1 --death 1
done
/usr/bin/time -l "$DEADEYE_EXE" --benchmark 240 --player 1 --death 1 --layer vision
```

