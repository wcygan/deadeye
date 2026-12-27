# Deadeye performance and replay checks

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

Each seek run sends 300 pointer down/up pairs to the displayed round timeline at deterministic nonsequential positions. The elapsed time includes rebuilding state, updating overlays, composing the full UI, submitting the frame and reading the pixels. For cached 2D at 1440 × 900, the p95 times to state update, submission and readback were 0.296, 1.867 and 2.608 ms respectively. These are cumulative measurements. All four runs met the 100 ms seek target.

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

## Bloodhound core telemetry & upstream feedback loop

Bloodhound is Deadeye's core engine for parsing, binary caching, spatial queries, and Layer-2 analytics. Keep end-to-end profiling split cleanly at the engine boundary so regressions and optimization opportunities route to the right codebase immediately:

- **Attribute every hot path by phase:** Record separate timings and memory peaks for Bloodhound engine phases (`prep`, `parse`, `merge`, `stats`, Layer-2 analytics, BHND `.bhc` encode/decode, `.blnav`/`.blmesh`/`.blpvs` load, spatial queries) versus Deadeye host work (child spawn, `staging/` write, DuckDB bulk append/query, SQLite commit, UI layout, Metal/Vulkan GPU pass, audio).
- **Track the gap to hardware speed limits:** Compare Deadeye's end-to-end numbers against Bloodhound's standalone release baselines on the same machine (cold full-match parse ~11–13 GB/s / ~20–25 ms per 270 MB match on 18-core M5 Max, BHND v3 `CacheView` scan `0.091 ms`, full `MatchData` reload `1.05 ms`, `AllPairsDist` reachability `0.27 ms` / 100 ticks). Large gaps point directly to unnecessary copies, missing `SchemaCache` reuse, redundant serialization, or process-spawn overhead.
- **Zero-workaround rule:** Never duplicate Bloodhound caches, re-parse whole demos when `ReplayIndex`/`read_range` or `CacheView` fits, or add ad-hoc Deadeye post-passes to work around an engine limitation. Instead, use the `bloodhound-feedback` skill (`.agents/skills/bloodhound-feedback/SKILL.md`) to file an anonymized `perf(...)` or `api(...)` issue on `wcygan/bloodhound` with exact phase timings, input sizes, RSS, and the proposed zero-copy / batch / `_with` / `_into` improvement.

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

