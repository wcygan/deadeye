# Verify Deadeye

Run from the repository root on an Apple Silicon Mac with a Metal device, Xcode Command Line Tools and Blood 0.0.25. The native tests need a graphical session even in headless mode. The initial dependency fetch needs network access unless the packages are cached. Tests of actual recordings use local files you have permission to review.

## Historical performance checks on M5 Max

Both `blood test --all-reaching` and `blood test --release --all-reaching` passed 274 of 274 tests on the 18-core Apple M5 Max. The release run used a local recording and an isolated catalog of 11 matches. `blood check` and `blood lint` passed with zero warnings. Lint still reports advisory items. The C23 and Objective-C sources passed `-Wall -Wextra -Werror` syntax checks. The replay measurements used Metal. Vulkan was compile-checked only.

The [performance report](docs/performance.md#release-checks) covers the worker, interruption and real offline review checks. The app was built directly from the checkout. The package and installation checks below describe an earlier build.

## Historical local verification for 0.1.0

On an Apple Silicon Mac with macOS 26.5.2 and Blood 0.0.19, all **191 tests** passed (`blood test --release`), including the `app/pack`, `worker/s2` (bootstrap, audio/radar extractors, streaming depot fetcher, shared dependency walker), `app/onboarding_tests`, `app/smoke_sim`, `app/audio`, and `app/render3d` suites. Check, lint and the optimized build succeeded with **0 Deadeye lint findings**, and strict `-Wall -Wextra -Werror -std=c23` checks passed with 0 warnings across `native/metal/`, `native/audio.m`, and `native/vulkan/`.

Clean-slate macOS end-to-end verification in an isolated `DEADEYE_HOME` with `DEADEYE_NO_EXTERNAL_PACKS=1` and no local CS2 installation or external packs verified:
- Fresh `--install-depot-downloader` (`SteamRE/DepotDownloader` v3.4.0 macOS arm64, `30.8 MB` zip, SHA-256 verified, atomic `0700` install into `$DEADEYE_HOME/tools/DepotDownloader`, `--version` verified) in **`2.34 s`** (`44.4 ms` idempotent re-run).
- Fresh `--fetch-map de_dust2 --no-external-packs --progress-json` producing `maps-v1/de_dust2.pack` (`900 MB`), `maps-v1/shared/players-v1.pack` (`17 MB`), `maps-v1/shared/viewmodel.pack` (`269 MB`, verified containing `shoot1_*`/`reload_*`/`draw_*` clips for AK-47, AWP, M4A4, Glock, USP/HKP2000), `maps-v1/shared/effects.pack` (`67 MB`), `maps-v1/shared/cues-v2.pack` (`9.6 MB`, 51 decoded 44.1 kHz mono PCM16 cues), and `maps/de_dust2/` (`manifest.json`, `radar_upper.webp` `166 KB`, `badge.webp` `14 KB`, extracted from CS2 `BGRA8888` LZ4 VTEX in `18.3 s` / `21.5 s` full local pack).
- Strict idempotency on re-run: `status=AlreadyInstalled`, `invocations=0`, **`46.2–47.0 ms`** wall-clock.
- Mid-flight `SIGKILL` interruption and resume: `.deadeye-fetching` preserved in-flight chunks, completed `pak01_dir.vpk` stayed on disk (`0` re-downloads on resume), and resumed cleanly in `10.24 s`.
- Visually inspected Retina captures from the clean-slate `$DEADEYE_HOME`: guided 3D onboarding card (`1080 × 700` & `1440 × 900`), live download progress bar card (`48%`, `Step 2 of 5 · Downloading CS2 map chunks`, `1080 × 700` & `1440 × 900`), Assets dialog (missing → all-Ready green badges), 2D Radar (`Overview 2347770_2937179926468589707`), 3D Follow (Dust II B Doors with skinned agents & Name+HP tags), and 3D Eyes (USP-S & AK-47 viewmodels without `pov-v1.pack`).
- `scripts/verify-offline.sh` passed against a real Dust II demo under `sandbox-exec (deny network*)`.

Real-pack runs with `DEADEYE_PACKS_DIR` also verified **17/17 pack tests** (all 7 CS2 map packs and 4 shared packs) and **11/11 render3d tests** (including zero-copy Metal 3 `de_mirage.pack` pixel readback, `.m3bin` warm progressive loading, `0.28 ms` 3-map VRAM LRU hit, and lazy `ak47`/`awp` `draw`/`shoot`/`reload` clips). Realistic Metal 3 (`deadeye-m3-v9.metallib`, 69 PSOs) visual verification covered Mirage, Inferno, Dust II and Nuke across `Follow` and `Eyes` at `1080 × 700`, `1440 × 900`, `2880 × 1800` and `3832 × 2400` Retina (including `32³` flood-filled smoke, held third-person weapons, wall-only X-ray, 3D analysis rays, stacked Name+HP tags, scoped AWP lens, flashbang whiteout, GPU-driven ICB with 2-pass SPD Hi-Z culling, and continuous subtick viewmodel/character animations with no spurious equip animation on POV switch/seek), plus collision-mesh and empty fallbacks. Live `BLOOD_UI_METAL_TRACE=1 --pace 60` verification in Dust II `Eyes` recorded `n=119`, `drops=0`, `presented=115`, and `64.8` changed frames/sec.

The packaged app passed the AppKit bridge, offline, multi-worker interruption (verified across Mirage and 628 MB Cache demos) and sandboxed offline `--fetch-map` scripts. The [collection run](docs/performance.md#full-library-and-correctness) covered all 188 files in the test folder and their 4,084 rounds, and the 4-worker `--import` benchmark ingested 10 pro demos (`3.33 GB`) in `1.76 s` (`1,888 MB/s`). All 188 collection demos were from game build 10955. Native captures covered Library, Overview, 2D Replay, 3D View and Settings at all three sizes below and at 1440 × 900 with 2× backing.

Visible window checks included the macOS picker with one and multiple files, launch and open-document delivery through Launch Services, queue cancellation and retry, a five-second lead-in, selecting overlapping players by their radar names, switching views at the same tick, note entry and reopening a bookmark after restart and cache rebuilding. The pasteboard test exercises the native destination. A physical Finder drag and the [five-player usability trial](SPEC.md#evaluation) have not been performed. Live Linux/Windows Vulkan 1.3 GPU execution (the C23 backend in `native/vulkan/` is compile-checked on macOS) and distribution signing remain unverified.

## Build and package

Start with the locked dependencies in the local Blood store. If needed, run `blood pkg fetch` once with network access. Use a fresh shell and an isolated library. These commands build the executable once and package it without local game assets.

```sh
export PATH="$HOME/.blood/bin:$PATH"
export DEADEYE_HOME="$(mktemp -d)"
blood --version
blood check --frozen
blood lint --frozen
BLOOD_NO_VERDICT_CACHE=1 blood test --frozen --all-reaching
BLOOD_NO_VERDICT_CACHE=1 blood test --frozen --release --all-reaching
python3 -B -m unittest discover -s scripts -p 'test_*.py'
just test-metal
scripts/test-vulkan.sh
blood build --frozen --opt 3 --lto thin -o ./deadeye
scripts/package.sh --no-build
codesign --verify --deep --strict --verbose=2 dist/Deadeye.app
plutil -lint dist/Deadeye.app/Contents/Info.plist
test ! -e dist/Deadeye.app/Contents/Resources/maps
export DEADEYE_EXE="$PWD/dist/Deadeye.app/Contents/MacOS/Deadeye"
"$DEADEYE_EXE" --help
```

The [package script](scripts/package.sh) normally checks and rebuilds the executable. Only use `--no-build` immediately after a successful build. Omit `--maps` for the default bundle, which uses Deadeye’s own artwork and looks for locally installed [map files](docs/guide.md#map-files). Without them, 2D and 3D show the setup panel. The 3D renderer also needs geometry. The bundle is ad hoc signed. Distribution signing and notarization are separate work.

Keep the absolute `DEADEYE_EXE` above for the [foundations checks](#foundations-checks) to exercise the signed bundle. Check that [package.blood](package.blood), [package.lock](package.lock) and the revision in [worker/cache.blood](worker/cache.blood) agree. A dependency update needs a cache compatibility decision and a repeat of the real-file and offline checks. Never edit the package cache to fix a dependency.

## Exercise actual recordings

Use a complete competitive match with a death between player samples. An independent score can be supplied in **starting CT, starting T** order. Omit `DEADEYE_TEST_SCORE` if you do not know the score. The score test then uses its own fixture. Set the expected score only for the recording it came from.

```sh
demo="$HOME/Downloads/match.dem"
export DEADEYE_EXE="$PWD/dist/Deadeye.app/Contents/MacOS/Deadeye"
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_TEST_DEMO="$demo" \
  blood test --release --show-output --timeout 120
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_PACKS_DIR="/path/to/packs" \
  blood test --frozen --show-output -k pack
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_PACKS_DIR="/path/to/packs" \
  blood test --show-output -k render3d
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_LIBRARY_BENCH=10000 \
  blood test --release --show-output --timeout 120 -k 'library scale'
scripts/test-window.sh
scripts/test-drop.sh
scripts/verify-offline.sh "$demo"
scripts/test-interruption.sh "$demo"
sandbox-exec -p '(version 1)(allow default)(deny network*)' \
  env DEADEYE_PACKS_DIR="/path/to/packs" "$DEADEYE_EXE" --fetch-maps de_mirage --out "$(mktemp -d)"
```

For the real-pack test, set `DEADEYE_PACKS_DIR` to the folder containing all seven map packs and the shared player, viewmodel and effects packs. Run the same command for each available layout. Map textures can be local or reference `shared/textures.pack`. The test resolves mip 0 of every texture in both layouts. It validates a present archive and samples its content keys, and fails on any unresolved shared reference.

The default suite uses generated fixtures. The opt-in tests exercise the actual parser and cache in private temporary libraries. See the [score example](docs/metrics.md#check-a-recording). The cache bypass matters when changing inputs between runs.

| Check | Evidence and failure conditions |
| --- | --- |
| [Worker](worker/ingest_tests.blood) | Cold parse, duplicate reuse, rebuild, cache binding and integrity, incomplete input, temporary file recovery, single-worker comparison and source protection. |
| [Match](app/match_tests.blood) and [equipment](app/economy_tests.blood) | Match totals, round tick boundaries, technical restart, side transitions, overtime, assists and trade windows. |
| [Replay](app/playback_tests.blood) and [clock](app/review_tests.blood) | Player samples, exact before/at death, damage and C4 state, missing positions, variable step, continuous subtick + velocity smoothing, stateless POV weapon equip/reload timing and deterministic seeks. |
| [UI](app/interaction_tests.blood) and [host events](app/host_tests.blood) | Route pointer and keyboard input against presented scene geometry. Cover overlapping players, name selection and panning, event selection, bookmark restart, text editing, held movement, Back, long queues, simultaneous events, comparison swap and layout lint. |
| [Library](app/library_tests.blood) and [filters](app/filter_settings_tests.blood) | Database migrations, interrupted transactions, unknown schemas, Unicode names, stale settings, moved files, edits, clear and rebuild. |
| [Viewport](app/viewport_tests.blood) and [alignment](app/alignment_tests.blood) | Shared aspect ratio, floor mask, zoom anchor, cropped pixels, missing artwork and rejected transforms. |
| [Studies](app/study_tests.blood), [spatial queries](app/spatial_tests.blood) and [perspective](app/perspective_tests.blood) | Event provenance, split floors, incomplete trajectories, obstruction, smoke, directed routes, camera conventions, wall occlusion and collision-mesh GPU pixel readbacks. |
| [Packs](app/pack/pack_tests.blood), [Source 2 worker](worker/s2/s2_tests.blood), [Smoke & Audio](app/smoke_sim.blood) and [Metal 3 renderer](app/render3d_tests.blood) | Postcard & `NADESPK` v5 round-trip and invariant rejection, VPK v2 / VRF v12 / KV3 / LZ4 / meshopt / BC1–BC7 & BC6H / AnimGraph2 / VTEX / physics extraction, shared & compact pack tools, chunk-level depot fetching with cancel and resume, `32³` voxel smoke flood-fill + HE blast holes, spatial audio attenuation/panning, 27 C ABI struct sizes, missing/corrupt fallback, `.m3bin` / `vmidx-*.bin` / `povfin-*.bin` v2 sidecar & VRAM LRU caching, lazy per-weapon `pov-v1.pack` clip loading, and synthetic + real `de_mirage.pack` Metal 3 readbacks (with FP32 Hable tonemap quantization guard). |

[The drop test](scripts/test-drop.m) sends file URLs and a non-file payload through a private pasteboard to the production AppKit bridge on a native window. It checks registration, hit testing and the first responder. It also drains 112 key events inside the test process to check ordering and prevent text input queue overflow. It does not simulate the full Finder gesture. Verify that manually with a disposable copy.

[The offline script](scripts/verify-offline.sh) uses macOS `sandbox-exec` to deny networking to the app and its subprocesses. It imports a nested folder, a duplicate and malformed inputs, tests a wrong rebuild, moves the temporary originals, renders without assets, refuses overwrites and invalid moments, damages only a disposable cache and compares the repaired overview pixel file with the first one. It checks SQLite integrity and source checksums.

[The interruption check](scripts/test-interruption.sh) stops its own batch writer before the catalog insert, tests writer exclusion, allows its parser to finish, kills that test writer and verifies reuse on restart. It runs once during first use and once with an existing setting. It checks for a complete or uninitialized schema at interruption, verifies the setting across both the crash and retry, and checks integrity and foreign keys after restart. It cannot simulate a power failure.

## Foundations checks

Run from the repository root with `just` and Python 3 on macOS. Use a folder of distinct recordings and one complete demo from that folder. Recovery runs without a window. Soak and the full comparison need an active desktop, at least two rounds, a first-player death, and matching radar and High 3D assets. Set `DEADEYE_MAPS` and `DEADEYE_PACKS_DIR` to your local asset folders.

```sh
export DEADEYE_EXE="$PWD/dist/Deadeye.app/Contents/MacOS/Deadeye"
just recovery "$demo"
just soak "$demo"         # 3 warmup cycles, then 12 measured cycles
just soak "$demo" 1200    # extended run, minimum 9 measured cycles
```

Each recipe uses disposable libraries. If `DEADEYE_EXE` is unset, it builds a temporary optimized release. The [runner](scripts/test-foundations.sh) stops on the first failing stage.

Record a baseline **once from a reference release** with the current measurement scripts. Use a fresh private directory outside the checkout. Keep the corpus, demo, machine, assets, display and power conditions the same for the candidate.

```sh
run_dir="$(mktemp -d)"
baseline="$run_dir/reference"
DEADEYE_EXE="$reference_exe" scripts/perf-gate.sh --record "$baseline" "$folder" "$demo"
export DEADEYE_EXE="$PWD/dist/Deadeye.app/Contents/MacOS/Deadeye"
just foundations "$folder" "$demo" "$baseline"
```

The full run requires a prior baseline including both populated libraries. It runs recovery, all `scripts/test_*.py` unit tests including the Metal pass and upload analyzers, the Settings storage review, the default replay soak and the [full performance comparison](#performance-regression-checks). It never records a replacement baseline. Keep the standalone offline review below as a separate release check.

### What the recovery and storage tests cover

`just recovery` runs the integrity, interruption, recovery and [upgrade tests](scripts/test-upgrades.py). The upgrade test uses disposable libraries with Deadeye schema versions 1–4. It interrupts migrations from versions 1–3 during the first and second log frames, checks rollback and retries. It compares a complete backup with a database-only copy that passes integrity checks but lacks recent reviews. It also moves the demo and rebuilds the cache. These tests simulate process interruption and partial writes. Physical power loss remains untested.

The [Settings review](scripts/verify-storage.py) checks that a missing source protects the remaining replay. It restores the source, confirms removal of one cache, restarts and verifies the match, favorite, bookmark, playback position and unrelated files. Reimport must reproduce the original cache bytes. Run it separately with `python3 -B scripts/verify-storage.py "$demo"`.

See [replay and library limits](docs/performance.md#replay-and-library-limits) for the measured workloads and thresholds.

## Import failures and offline review

Point `DEADEYE_EXE` at the release executable. The scripts create disposable libraries under the temporary directory. For the review, set `DEADEYE_MAPS` and `DEADEYE_PACKS_DIR` to matching local assets and use a complete 64 Hz recording. Pick a death with five seconds of recorded lead-in and both Follow and Eyes poses. The graphical checks need an active desktop.

```sh
scripts/test-workers.sh "$demo"
scripts/test-recovery.py "$demo"
scripts/test-integrity.py
scripts/verify-review.py "$demo" --width 1080 --player 1 --death 1
scripts/verify-review.py "$demo" --width 1440 --player 1 --death 1
```

The worker test checks cancellation and recovery, a blocked cache destination, corrupt and truncated inputs, a killed child and two copies with one catalog entry. It damages the cache tag and body separately, verifies that the same child reproduces the original bytes and checks reuse after repair. It also tries invalid fields against the telemetry validator.

[The recovery test](scripts/test-recovery.py) moves a disposable demo and limits file size during offline reimport to force a partial write to SQLite’s write-ahead log. The import must fail explicitly. After reopening, the original path, favorite, resume position, review history, note and settings must remain intact. One unrestricted retry must update the path without duplicating the match. The test checks SQLite integrity, foreign keys and both recording checksums. It simulates a short write without filling the disk.

[The integrity test](scripts/test-integrity.py) checks a healthy library, a missing file, damaged and stale indexes, foreign and newer databases, and a bookmark whose match is missing. That bookmark exists only in the write-ahead log. The test checks that the diagnostic sees it and that import stops before creating worker directories.

[The offline review](scripts/verify-review.py) denies network access, selects a player and death through the displayed controls, plays the lead-in and switches perspectives. A temporary SQLite trigger rejects the first bookmark save. The test checks that no note was written, removes the trigger and retries from the same editor without retyping. It tests session restore, then opens the bookmark with restore disabled. Before the third restart it saves a different player and tick and flips one bit in the replay cache. Opening the bookmark with restore disabled must rebuild the original cache bytes and pause at the saved match, player, round and tick. The test checks that SQLite still contains exactly one match and one copy of the original note, verifies database integrity and compares the source checksum. Intermediate screenshots stay private.

## Performance regression checks

Use a source folder and one complete replay from that folder. Run under the same display and power conditions with other benchmarks stopped. Each invocation builds with `--opt 3 --lto thin` unless `DEADEYE_EXE` selects a prebuilt binary. Use a new directory for each output. Keep raw captures and profiles outside the checkout.

```sh
run_dir="$(mktemp -d)"
scripts/perf-gate.sh --record "$run_dir/baseline" "$folder" "$demo"
scripts/perf-gate.sh --compare "$run_dir/baseline" --output "$run_dir/comparison" "$folder" "$demo"
```

Each import and replay workload uses one warmup and three timed passes with `--profile-json` and `--trace`. The populated libraries use seven timed passes. Add `--library-only` to both commands for a separate headless comparison of just those libraries. The default measures 60 seeks, 60 playback steps and 120 live tick advances per view. Pass `--soak` on both full invocations to measure 600 of each and exercise capture beyond the HUD ring. This option is independent of `just soak`. Use a recording with at least ten seconds of review remaining and valid camera poses.

A pause, a window close or a gap over one second can interrupt `--pace`. After at least one measured presentation, the CLI returns 7 and retains the profile and trace when requested. The gate checks their privacy, writes `*.interrupted.json` and `*.interrupted.trace.json` when an output directory was requested, then fails the run. Compare `frame_summary.tick_advances` with `replay.samples` for the completed and requested counts. The comparator rejects a partial profile on either side.

The comparison adds `--compare-baseline` on timed passes. The script accepts only known profile and trace fields. It checks the fresh catalog against a separate listing of visible recordings and the cache filenames and sizes against the catalog and profile. Input paths stay in memory. The gate computes the rates and wrapper tax again from byte counts and trace durations. It matches worker segments to their parent parses, rejects overlapping work on one thread and checks the thread budget and allocation totals. It also checks the keyframe scan inside preparation and each catalog read inside its SQLite transaction. The worker test exercises these checks by changing real import traces.

The gate keeps isolated replay and concurrent import measurements separate. For replay, it checks that cache verification precedes decoding and that map alignment waits for the recording, radar and spatial assets. It matches the first frame to its trace, verifies that playback starts after the window is ready, checks foreground job processing and GPU and CPU intervals, and reconstructs the timing distributions and latest 32 hitches. Time to first frame and time to live playback use the same 10% regression limit as frame latency.

The gate sums the UI thread’s Blood heap requests and requested bytes from every `seek` and `frame` event. Both totals must match the profile, and each hitch must match its event. For identical workloads, any increase in either total for seeks or playback counts as a regression. Record a new baseline if an older profile lacks those counters.

Missing measurements, failed integrity checks, dropped frames, worker restarts, sequential fallbacks and incompatible workloads fail the run. A metric beyond the comparison limit in two of three runs fails the comparison. Add `--require-targets` to require the [absolute targets](docs/performance.md#replay-timing), including zero hitches and peak child RSS below 500 MiB in every timed pass. The radar limits include readback. The 3D playback limit applies to submission. The script still reports absolute misses without this flag.

### Investigate a playback regression

Keep the recorded reference and the failed comparison. A saved baseline captures the machine's load, display timing and file residency at the time of recording. Those conditions can change even when the binary stays the same.

Run both releases from the same working directory on the same Mac. Compare two standalone executables or two app bundles. Mixing them can change how Deadeye finds resources. Use identical build flags, demo, local radar artwork, 3D packs, display settings and power mode. Keep the window visible and other benchmarks stopped.

Use absolute paths to both executables. For an app bundle, point to `Deadeye.app/Contents/MacOS/Deadeye` inside the build directory. Choose the view that failed.

```sh
DEADEYE_EXE="$candidate_exe" scripts/perf-gate.sh --pair-replay "$reference_exe" \
  --view follow-live --pairs 8 "$folder" "$demo"
```

Choose `radar`, `follow` or `eyes` with a `-live`, `-1x` or `-2x` suffix. Use an even number of pairs, at least four. Add `--soak` if the original run used it. The diagnostic warms each release once, then alternates which release runs first. It reports both medians and counts how often the candidate exceeds the reference in the same pair.

A metric fails if a strict majority of pairs exceed its limit. The limits allow 10% more latency, 5% more peak resident memory and no increase in allocations, allocated bytes or hitches. Dropped frames, missing measurements and incompatible workloads fail the diagnostic. A passing diagnostic can help isolate timing noise. **It does not override a failed release check.** Repeat the full comparison against the original reference after investigating the cause.

## Metal renderer checks

Run `just test-metal` on macOS 15 or later with Metal 3. The [runner](scripts/test-metal.sh) builds the standalone checks in a private temporary directory with warnings treated as errors, runs them with `MTL_DEBUG_LAYER=1` and removes the binaries on exit. It needs no app bundle, map assets or existing library.

- [Blend](scripts/test-blend.m) compares the production shader with full lighting at 1× and 4× MSAA, including transparent texels and tiny positive alpha.
- [Hi-Z](scripts/test-hiz.m) checks every first-level depth value against a CPU reference and reuses one indirect command buffer across temporary camera-cut depth and final visibility passes.
- [Uploads](scripts/test-uploads.m) reads synthetic geometry, padded mips, cube arrays, a compressed lightmap and pitched 3D probes back from the GPU. It checks direct and mapped uploads, invalid ranges, early EOF, context reuse and release of both staging slots. Overwriting each shared texture’s source immediately exercises the copy path, including oversized inputs.
- [Recovery](scripts/test-metal-recovery.m) exercises the renderer after a resource allocation failure.

For a real pack, [profile Metal startup](docs/performance.md#profile-metal-startup) in an isolated library. Use the same match and camera for each launch. Check that a valid saved sidecar is reused on the next launch.

## Vulkan smoke check

Run [`scripts/test-vulkan.sh`](scripts/test-vulkan.sh) with C23 Clang. It links the renderer symbols imported by Blood and checks upload and recovery behavior with a fake Vulkan dispatch table. No Vulkan SDK or device is required. Live driver and window tests still require Linux or Windows hardware.

## Rendering and timing

Use an empty test library for UI experiments. `--benchmark`, `--pace` and `--capture` use cached avatars or the usual placeholder and skip avatar downloads. Captures include player names. Keep them private. Each `--capture` requires a new, writable PNG path. The command-line importer prints local content keys and scores to standard error.

```sh
scratch="$(mktemp -d)"
export DEADEYE_HOME="$scratch/library"
"$DEADEYE_EXE" --import "$demo"
for size in 1080x700 1440x900 1920x1080; do
  for page in library overview radar world; do
    "$DEADEYE_EXE" --page "$page" --width "${size%x*}" --height "${size#*x}" \
      --capture "$scratch/$page-$size.png"
  done
done
"$DEADEYE_EXE" --page radar --player 1 --death 1 --retina \
  --capture "$scratch/lead-in-2x.png"
"$DEADEYE_EXE" --packs "/path/to/packs" --quality high --page world --camera eyes \
  --death 1 --width 1440 --height 900 --retina --capture "$scratch/eyes-2x.png"
"$DEADEYE_EXE" --packs "/path/to/packs" --quality high --page world --camera follow \
  --death 1 --width 1440 --height 900 --retina --benchmark 60
"$DEADEYE_EXE" --page radar --layer sight --capture "$scratch/sight.png"
"$DEADEYE_EXE" --page overview --dialog economy --capture "$scratch/economy.png"
open -n --env "DEADEYE_HOME=$DEADEYE_HOME" "$PWD/dist/Deadeye.app"
```

Switch `--player` to a slot with at least one death. Slots, rounds and deaths are one-based. Ticks are absolute. An out-of-range moment must fail without writing an image. Without `--match KEY` a review starts from the most recently reviewed or first available entry. Use `--compare KEY --round N --other-round M` for same-map opening comparisons. For missing-file tests set `DEADEYE_MAPS` and `DEADEYE_SPATIAL_ROOT` to nonexistent directories in the disposable folder.

Run the following with valid map assets. The measurements use their own disposable libraries. The collection script needs sufficient free space for a complete set of binary caches. The window run opens and closes visible windows. Leave them unobstructed and avoid other build or GPU work during timing.

```sh
scripts/measure.sh --world --death 1 --during-import "$HOME/Downloads/OtherDemos" "$demo"
scripts/verify-collection.sh --first-death --states "$HOME/Downloads/CompleteDemos"
```

The collection script imports the folder into a temporary library and opens every recording in a fresh process with networking disabled. Omit `--first-death` to open at round one instead of the lead-in to player one’s first death. `--states` runs an additional Blood test on that library before cleanup. It needs the source checkout, compiler and competitive matches with deaths between samples. The checker requires confirmed points and complete rounds. It also accepts a final surrender during the buy when the result and side agree and both the freeze end and official end are absent. In that case it checks the partial flag and verifies that the round contributes a point and no live deaths. It reconciles the scoreboard with live kills, checks each player sample in the round and seeks to exact deaths, damage, bomb and utility events. See [method and results](docs/performance.md).

## Manual release checklist

1. Launch a new library. Drop a demo from Finder, use the native picker for another, then open a file from Finder with the app already running. A renamed copy leaves the number of matches unchanged.
2. Import a folder in the background. Start playing an existing match. Cancel one job and the remaining queue. Check status counts and retry a canceled file. Quit during a separate test import and check the next launch.
3. Search with **⌘F**. Press Return. Inspect a score, side swap, overtime and equipment. Select a death. Compare **R** and **G** ticks with the tick rate and round start. Inspect a teammate, then press Esc twice and check the original player and library search.
4. Pause and step. Click a timeline mark, scrub, change speed and zoom under the pointer. Switch floors on Nuke. Try sightlines, smoke placement, trades and two same-map recordings. Check a known kill with a flash or smoke. Toggle **V** during playback. Hold and release a free-camera key while paused.
5. Save a bookmark, restart offline, open it from Bookmarks, and check match, player, round and paused tick. Confirm clear and rebuild in the disposable library. Try a wrong file with Locate. Check that saved notes and the original recording remain unchanged.
6. Review the actual captures at each size and inspect a native Retina window. Check focus, long names, missing assets, cluster labels, unclipped clocks and both rosters. A successful layout lint cannot confirm readable artwork or correct interaction.

Quit the test app before archiving or removing the disposable directory. The default personal library lives separately. Use `unset DEADEYE_HOME` before a normal command-line launch.
