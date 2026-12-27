---
name: perf-feedback-loop
description: >-
  Run Deadeye's end-to-end performance and telemetry feedback loop across
  Bloodhound core, DuckDB/SQLite storage, and 2D/3D playback: measure
  phase-split waterfalls, isolate engine vs. host bottlenecks, file upstream
  perf/API issues on wcygan/bloodhound via $bloodhound-feedback, and close the
  loop across crosslinked wcygan/deadeye and wcygan/bloodhound issues.
---

# Deadeye ↔ Bloodhound performance feedback loop

Bloodhound is Deadeye's core parsing, caching, spatial, and Layer-2 engine.
This skill keeps Deadeye and Bloodhound moving together toward hardware speed
limits by attributing every bottleneck accurately and routing engine gaps
upstream instead of piling up app-side workarounds.

## Related skills & repositories

- **In `wcygan/deadeye`:**
  - `$bloodhound-feedback` (`.agents/skills/bloodhound-feedback/SKILL.md`):
    pre-authorized skill for posting anonymized bugs, `perf(...)`, and
    `api(...)` issues directly onto `wcygan/bloodhound`.
- **In `wcygan/bloodhound`:**
  - `$perf-feedback-loop`: triages incoming Deadeye perf/API issues, profiles
    and fixes engine bottlenecks, verifies `./bench/run.sh --native`, and
    crosslinks the fixing SHA back onto `wcygan/deadeye`.
  - `$bloodhound-library`: consumer GitHub dependency pin updates and
    lockfile verification.
- **Anchor architecture & telemetry issues:** `wcygan/deadeye#12` (dual-store
  `library.sqlite3` + `analytics.duckdb` + BHND v3), `wcygan/deadeye#13`
  (ingest waterfall, storage counters, 512-frame hitch ring, `--profile-json`)
  ↔ `wcygan/bloodhound#22` (zero-alloc `ParseProfile` / `CacheProfile` /
  `SpatialProfile` + Chrome Trace).

## 1. Measure and split by boundary

Before optimizing anything, measure release builds (`--opt 3 --lto thin`, see
`docs/performance.md`) and split wall time, allocations, and peak RSS across
the engine/host boundary:

- **Bloodhound core phases:** `prep`, `keyframe_scan` (and `fallback_sequential`),
  `parse` (plus worker `min`/`p50`/`max` straggler ratio), `merge`, `stats`,
  Layer-2 analytics, BHND v3 `.bhc` encode/decode, `.blnav`/`.blmesh`/`.blpvs`
  load, and spatial queries (`CacheView`, `ReplayIndex`, `VisibilityScene`,
  `AllPairsDist`, `ReachableBitset`).
- **Deadeye host phases:** `--ingest` child spawn, `mmap`, `staging/` write,
  DuckDB bulk append & query (`row_groups_total` vs. `row_groups_pruned`,
  `uncompacted_stage_files`), `library.sqlite3` WAL commit/load, UI layout,
  Metal 3 / Vulkan GPU encode & complete, and CoreAudio cues.

Compute the four speed-limit ratios alongside raw milliseconds:
1. **Parse rate:** `GB/s` vs. Bloodhound's standalone baseline (~11–13 GB/s on
   18-core M5 Max) and worker balance (`p50 / max > 0.85`).
2. **Import wrapper tax:** `total_import_ms / bh_parse_ms`.
3. **Frame & seek headroom:** `work_p95_ms / 15.625 ms` (64 Hz, `drops == 0`)
   and `CacheView` / spatial budget (`< 0.3 ms`).
4. **Amplification:** `bhc_bytes / dem_bytes`, `duckdb_bytes / dem_bytes`, and
   `peak_rss / dem_bytes`.

## 2. Route fixes to the right repo (zero workarounds)

- **Deadeye host/storage/GPU bottleneck:** Fix directly in Deadeye (and track
  larger changes on `wcygan/deadeye`, referencing `#12`/`#13`).
- **Bloodhound core bottleneck or missing API:** Never hide it behind a
  Deadeye workaround, duplicate cache, redundant copy, or whole-demo re-parse.
  Invoke **`$bloodhound-feedback`** (pre-authorized) to file an anonymized
  `perf(...)` or `api(...)` issue on `wcygan/bloodhound` containing:
  - Pinned Bloodhound SHA (`package.blood`) and hardware/cores/build flags
  - Anonymized phase-split timings, input bytes/rows, RSS, and speed-limit gap
  - Proposed raw/zero-alloc (`_into`/`_with`/batch/streaming) contract
  - Crosslink to the relevant `wcygan/deadeye` issue (e.g., `#13` or `#1`–`#11`).

Never include local paths, real demo filenames, player names, SteamIDs, or
match share codes in any public GitHub issue or comment.

## 3. Close the loop when Bloodhound ships a fix

Check crosslinked issues to see when upstream fixes land:

```sh
gh issue list -R wcygan/bloodhound --state all --limit 30
gh issue list -R wcygan/deadeye --state open --limit 30
```

When a Bloodhound fix lands on `wcygan/bloodhound` `main`:
1. Bump the `bloodhound` `rev` in `package.blood`, run `blood pkg lock` and
   `blood check && blood test` (following Bloodhound's `$bloodhound-library`
   workflow).
2. Re-run the exact before/after Deadeye benchmark (`docs/performance.md`) and
   verify improved phase timings, RSS, and 0 regressions.
3. Update `docs/performance.md` with plain measured deltas and post the
   verified end-to-end result on the crosslinked `wcygan/deadeye` /
   `wcygan/bloodhound` issues (getting user approval before editing/closing
   `wcygan/deadeye` issues or pushing repo commits).
