# Deadeye architecture

Deadeye is one native Blood executable. The main process owns the window and the SQLite catalog. A child of that executable handles a recording. The [manifest](package.blood) uses Bloodhound’s public library at commit `7c81bba306a2623f00f946efa74e04d62940cc0c`. The [lockfile](package.lock) records the source commits and package hashes. No sibling checkout participates in a build.

```text
Finder, picker, drop, command line
                 │
        main window and queue ────────────── SQLite catalog
          │       │         │                  ↑
          │       │         └─ up to 4 imports ── child processes
          │       │                                │
          │       └── open worker ────── binary replay cache
          │                ├─ match and event index
          │                ├─ radar images and transform
          │                └─ navigation, geometry and .pack discovery
          │       └── pack worker ────── explicit --fetch-maps child
          │
       Review at (round, tick) ── tactical evidence + spatial CoreAudio cues
          ├── 2D radar and overlays
          └── 3D Metal 3 texture (NADESPK v5 .pack, async UI overlap) or collision-mesh fallback
                 │
           Blood UI scene
```

Only the main process commits a successful child report to the catalog. All arrows involving external recordings are reads. See [Testing](TESTING.md) for the release checks.

## Host, jobs and ownership

[main.blood](main.blood) resolves the data directory, acquires the library lock and enters a scoped task pool. One library can have one writer. The lock is released after child cancellation and worker joins. The desktop host remains on the main thread. [app/jobs.blood](app/jobs.blood) runs five independent tasks.

| Task | Input and output | Lifetime |
| --- | --- | --- |
| Discovery | Expand files and folders or measure cache storage. Return paths, problems or totals. | Check cancellation during traversal. Skip hidden children and directory links. |
| Import | Up to four `--ingest-worker` children handle one request at a time. Each reuses a schema cache and an encoder buffer. The parent divides its thread budget across active lanes. | Cancel by job ID. Retry a lost worker once in a new process. The main process commits ready receipts in one transaction per drain. It applies the affected catalog rows and refreshes the library once after commit. |
| Open | Decode the match, load radar images, discover local `.pack` files read-only and read spatial layers concurrently. Validate alignment against the recording. | Each result carries its request number. The window discards stale results after cancellation, source changes or removal. A comparison reuses the active map. |
| World3D | Prepare uncached maps on the background `world3d_work` lane. Keep up to three inactive maps for reuse. | Discard stale results by request number. Only a verified resident map can reactivate on the interactive UI thread. |
| Pack | Run one `--fetch-maps` child for every wanted map, only when the user clicks **Download CS2 maps** or uses the command line. | Reads Valve's file list and downloads only the parts of CS2 that Deadeye reads, using the pinned [depotfetch](https://github.com/wcygan/depotfetch) library (`worker/s2/depot.blood`). This child is the only process given that network access. Streams `FetchEvent` JSON lines over stdout. Each `ready` event unlocks one map while the rest continue. Cancelling stops the whole child process group. The next run checks the staged parts by SHA-1 and fetches only what is missing. |

A matching path and texture limit only suggest a cache hit. [WorldCache](app/render3d.blood) checks the host and shared pack roots, reopens the map, checks the key derived from its path, export hash and texture limit, and confirms Metal can activate it. A stale hint sends interactive preparation back to the worker without starting an upload on the UI thread.

On Macs reporting up to 8 GiB of physical memory, [Metal](native/metal/m3_context.m) trims the least recently used inactive maps against a 1.5 GiB budget. It reserves the incoming pack size before upload and uses estimated map allocations afterward. The active map can exceed the budget. Returning to an evicted map requires another upload. Shared characters and weapons can survive the switch.

The separate parser process gives imports their own memory lifetime and allows cancellation during parsing. It is a failure boundary, with the application’s ordinary local permissions. Treat external files as untrusted input. Only use trusted map assets. [Import and recovery](docs/import.md) covers bounded file reads, source rechecks, parser fallback and atomic publication.

[app/state.blood](app/state.blood) defines typed messages and UI state. View builders declare controls and routes without touching files. Actions that need the host accumulate as requests, which [app/io.blood](app/io.blood) handles outside layout. Confirmation captures the intended note or cache operation once. Shutdown drains persistent requests, checkpoints paused review state and saves filters before releasing the host. Edits stay local.

## Recording, catalog and identity

1. The [worker](worker/ingest.blood) reads source bytes through a read-only mapping. It requests all datasets and four-tick player sampling from Bloodhound. A suspect round sequence triggers a single-worker parse through the same library.
2. The [cache](worker/cache.blood) contains Bloodhound’s binary match plus the content key, parser revision, schema, dataset mask, sampling interval, timers and integrity check. A rename publishes the result. On a cache hit the import worker decodes the events and reads roster observations through a bounded `CacheView`. Opening a review loads the full match. Replacing a cache preserves user metadata. Bump the revision string with the pin and advance the cache schema when its interpretation changes.
3. The [catalog](app/library.blood) stores small match rows, review positions, settings and notes. A successful reimport updates the location and derived metadata while retaining user data. A note uses a recording key, exact tick, player ID and round. A display name is only a label. See [storage and migrations](docs/storage.md) for the database schema and backup procedure.
4. The UI keeps a searchable catalog, the active review and at most one comparison review. Opening another review can transiently retain both the previous model and an incoming model. The current match stays usable until a replacement succeeds. Only the current map needs a set of graphics resources.

## Cross-match analytics (planned: SQLite + DuckDB + Bloodhound)

Cross-match analytics, scouting, and multi-demo rollups (tracked in `wcygan/deadeye` `#1`–`#12`) extend Deadeye without merging transactional catalog state, columnar analytics, or real-time playback into one store:

| Store | Role & durability | Owner & concurrency |
| --- | --- | --- |
| `library.sqlite3` (`bsqlite`, WAL) | Durable source of truth for human and catalog state (`matches`, `notes`, `settings`, plus planned `saved_lineups`, `playbook_labels`, `rosters`, and `analytics_schema_ver`). Backed up by users; never wiped on Bloodhound upgrades. | Main process writes (WAL safe for concurrent reads/external inspection). |
| `analytics.duckdb` (narrow `native/` C bridge) | Disposable, rebuildable columnar store (~150–300 MB per 1,000 matches) holding only derived Bloodhound Layer-2 tables (`shot_outcomes`, `kill_credits`, `death_responses`, `round_buys`, `team_round_buys`, `drop_edges`, `utility_effects`, `pairwise_matrix`, `spatial_role_features`, `utility_sequences`, `site_timings`). | Main process owns the sole write connection; attaches `library.sqlite3` read-only (`ATTACH ... TYPE SQLITE, READ_ONLY`) for zero-glue joins between user notes/labels and derived analytics. |
| `cache/` (BHND v3 `.bhc`, `.pack`, `.blnav`/`.blmesh`/`.blpvs`) | Immutable content-addressed binary replay and spatial caches. | Bloodhound and the renderer read these files directly. Playback uses in-memory match data and spatial handles without querying SQL each frame. |

**Planned analytical import**

The current import writes the replay cache and commits the SQLite catalog. Analytical staging and DuckDB timings remain unavailable until the following work lands.

1. Extend the existing `--ingest-worker` handoff with immutable per-match column files under `staging/`. Only the parent opens either database.
2. On child success, the main process bulk-appends the staged files into `analytics.duckdb` (ordered by `(map_name, match_mtime, match_fingerprint)` so row-group zonemaps prune scans to 1–5 ms across 1,000 matches and avoid opening thousands of small files), removes the staging directory, and commits the match row (`analytics_schema_ver`) in `library.sqlite3`.
3. Every derived table is append-only / delete-by-`match_fingerprint`, keyed by `(match_fingerprint, map_name, round_num, tick)`, and stores raw counts/sums rather than pre-averaged percentages. Single-match views filter `WHERE match_fingerprint = ?`; multi-match views `GROUP BY` over the exact same tables; every row links straight back to `(match_fingerprint, round_num, tick)` in the 2D/3D replayer.
4. When Bloodhound upgrades a schema or calibration curve, Deadeye bumps `analytics_schema_ver` and rebuilds only outdated matches into `analytics.duckdb` from `cache/` or original `.dem` files without risking any user data in `library.sqlite3`.

## Time and evidence

[Match summaries](app/match.blood) assign stable teams and track side changes from roster observations. A round has a start, freeze end, result and last playable tick. Missing or contradictory evidence can produce a partial result. The UI and worker use the same [metric definitions](docs/metrics.md).

[Review](app/review.blood) owns the playhead. Elapsed monotonic time, playback speed and the recording’s tick rate advance it. Fractional ticks carry forward. A gap of more than a second pauses playback. The freeze setting changes the entry point for a new round. A reference to a selected event survives a change of player. [Markers](app/markers.blood) distinguish different events sharing a tick by dataset and row, or by persistent bookmark ID.

[Playback](app/playback.blood) builds a sorted event index once per recording. Each paused seek starts with the latest eligible sample group, then resolves round-local events up to the target tick. This handles recording events between samples, including a kill before the next health snapshot. Paused results never depend on the previous seek. Smoothing only changes presentation during playback, using continuous subtick and velocity (`vx`/`vy`/`vz`) interpolation. It requires adjacent valid, living samples on the same side and in the same round. Missing data, a lethal event, an excessive gap or a large teleport interrupts the blend. Stateless POV weapon-timing lookup (`find_pov_weapon_timings`, memoized in `PovTimelineCache`) scans `data.snapshots` so POV switches and seeks never trigger spurious equip (`draw`) animations.

[Analysis](app/analysis.blood) computes the requested layer from that review. Opening paths and match-wide groups are reused until their inputs change. A different recording, floor, player, side, round or comparison invalidates the relevant result. Each aggregate keeps links back to [its source evidence](app/study.blood). Bloodhound performs mesh, navigation, control and pathfinding queries. The [spatial guide](docs/spatial.md) distinguishes the recorded data from the estimates.

## Drawing a frame

- [Artwork](app/artwork.blood) converts world coordinates to normalized overview coordinates. The x axis starts at the manifest’s left coordinate. The y axis points down from its top coordinate. An exact altitude split belongs to the upper floor. [Alignment](app/alignment.blood) checks a distributed sample against bounds and, on cutout art, opacity on the recorded floor. It can reject a mismatched file. It cannot identify every revision of a map.
- [The viewport](app/viewport.blood) fits both floors and valid player positions to the available space. The texture, projected points, distance radii and pointer hits share one integer crop and one scale. A pan, zoom, floor change or follow movement updates the uploaded image only when the crop changes. The UI retains the decoded art.
- [Realistic 3D rendering](app/render3d.blood) loads `NADESPK` v5 map packs (`app/pack/`, including `--compact` VPK-linked packs resolved at runtime when a local CS2 install is present) plus optional shared packs (`textures.pack`, `players-v1.pack`, `viewmodel.pack`, `pov-v1.pack`, `effects.pack`, `cues-v2.pack`) into [the Metal 3 TBDR engine](native/metal/m3_context.m). It renders all eight CS2 shading families using FP16 (`half`) PBR/lightmap/fog/GTAO/bloom shaders and FP32 Hable/LUT post-processing (pipelines compiled in parallel and cached in `deadeye-m3-v12.metallib`), GPU-driven `MTLIndirectCommandBuffer` draws (`WorldRes` fragment argument buffer), 2-pass SPD Hi-Z occlusion culling, hardware MSAA depth resolve directly into `depth2d<float>`, fused single-TG exposure reduction, 3-dispatch 13-tap Karis/Jimenez bloom on `RG11B10Float`, half-res 1× skybox drawn after opaque geometry, [mapped or staged uploads](docs/perspective.md#loading-a-map), `MTLHeap` BC1–BC7/BC6H texture slabs with `max_tex_dim=1024` Low/Medium capping, upfront mip-0 uploads via the background `world3d_work` lane (progressive mip-2→0 streaming retained as an optional mode), flat sidecar caches ([app/render3d_cache.blood](app/render3d_cache.blood): `.m3bin`, `vmidx-*.bin`, and `povfin-*.bin` v2 at `4.2 KB`), persistent shared textures across map switches (`DEYE_M3_SHARED_TEX_FLAG`), per-tick pose/smoke caching, and async `begin_world3d`/`finish_world3d` CPU/GPU overlap with Blood UI layout. For opaque geometry at 4× MSAA with the prepass and debug views disabled, Metal can use a specialized fragment shader that omits screen-space occlusion and debug branches. Once water and glass finish reading the opaque scene copy, smoke compositing reuses the same full-resolution HDR texture. On top of the map it draws skinned CT/T agents with third-person held weapons, lazy per-weapon POV viewmodels with continuous `tick + subtick` `draw`/`shoot`/`reload`/`lookat` clips from `pov-v1.pack` (and stateless snapshot-derived equip/reload timing), CS2 sniper/rifle scope overlays and first-person flashbang whiteout, wall-only 3D X-ray outlines, 60 ms bullet tracers and muzzle glows, 3D analysis rays (`sight`, `trades`, `trails`), stacked floating 3D Name+HP tags, fire flipbooks, and true `32³` voxel flood-filled smoke with HE blast-hole carving ([app/smoke_sim.blood](app/smoke_sim.blood)). When an external `.mesh` is absent, the open worker loads the `.pack`’s embedded `AWMH` v1 collider into `spatial.visibility` for Follow camera clearance, sightlines and smoke flood-fill.
- [Spatialized 3D audio](app/audio.blood) and [native/audio.m](native/audio.m) decode `shared/cues-v2.pack` lazily during interactive 1× playback (never in headless `--capture` or `--benchmark` runs) and play distance-attenuated, stereo-panned gunshots, footsteps, grenade throws/detonations and bomb cues through CoreAudio (`AudioToolbox`), silencing cleanly on pause, seek, round change or mute (`M`).
- [Collision-mesh 3D fallback](app/perspective.blood) and [native/perspective.m](native/perspective.m) remain intact and activate automatically whenever no `.pack` is available for a map. Both renderers size the target in physical Retina pixels (clamped to 4,096) and publish zero-copy via `sh.bind_external`. Free movement has an independent wall clock and releases its keys on blur, modal entry or a view change. See [3D rendering](docs/perspective.md).
- [Source 2 asset extraction](worker/s2/) parses VPK v2 archives, Valve Resource Format v12, KV3, LZ4/Zstd, meshoptimizer buffers, VTEX textures (with pure-Blood BC1–BC7/BC6H/BGRA8888 decoders), AnimGraph2 `.vnmskel_c`/`.vnmclip_c` assets, `.vsnd_c` v4/v5 audio cues (`worker/s2/audio_extract.blood` → `shared/cues-v2.pack`), Valve KeyValues 2D radar overviews (`worker/s2/radar_extract.blood` → `<data_dir>/maps/<map>/manifest.json` + WebP), and physics colliders in pure Blood. It also draws Valve's map and team logos (`worker/s2/logos.blood`). It includes resumable `--fetch-maps` that follows each map's and shared pack's dependencies, local VPK packing (`--pack-map`, with optional `--compact` VPK-linked mode), shared pack building (`--pack-shared`), and cross-map texture deduplication (`--dedup-textures`).
- The host redraws on changed data, input, exposed resources and viewport changes. A batch of keyboard events can commit a frame while routing. The display loop checks pending submissions even on an idle scene step. Headless tests drive the same controls, layouts and GPU presentation, including Retina backing.

## Package and platform choices

Blood UI provides native input, accessibility, system text, Metal presentation, file dialogs and offscreen rendering. The image package decodes artwork and writes PNGs. The bsqlite package handles the local database. Blood’s task, synchronization and filesystem APIs provide the worker channels and private atomic files. The standalone GPU package in Blood 0.0.19 has resource primitives and a simulator. For live Metal rendering, the UI host’s external texture interface gives the 3D pass a native presentation path.

Generic video timelines and motion curves cannot own exact CS2 event ordering. A small tick clock and Bloodhound’s columnar data avoid maintaining a parallel animation timeline. Bloodhound already supplies the graph and binary match format. A second graph or general-purpose match cache would duplicate those structures.

[app/platform.blood](app/platform.blood) and [native/desktop.m](native/desktop.m) isolate Finder events, file drops, the writer lock and startup errors. The macOS bridge stops a nonblocking AppKit drain after eight key presses to stay within the UI host’s 16-entry text input queue. AppKit retains the rest for the next poll. The package currently ships for Apple Silicon macOS via Metal 3 (`native/metal/`) and CoreAudio (`native/audio.m`). [app/render3d.blood](app/render3d.blood) communicates across a narrow C ABI (`deye_m3_*`), and [native/vulkan/](native/vulkan/README.md) provides a matching C23 Vulkan 1.3 backend plus 51 GLSL 4.60 shaders (`scripts/compile-vk-shaders.sh`) targeting Linux and Windows GPUs. The Vulkan 1.3 C23 implementation is compile-checked with 0 warnings on macOS (`-std=c23 -Wall -Wextra -Werror`) and awaits live runtime validation on Linux/Windows hardware alongside platform host bindings, audio, packaging and real-file checks before claiming non-macOS support.
