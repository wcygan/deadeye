# Verify Deadeye

Run from the repository root on an Apple Silicon Mac with a Metal device, Xcode Command Line Tools and Blood 0.0.19. The native tests need a graphical session even in headless mode. The initial dependency fetch needs network access unless the packages are cached. Tests of actual recordings use local files you have permission to review.

## Local verification for 0.1.0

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

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood --version
blood pkg fetch --frozen
blood check
BLOOD_NO_VERDICT_CACHE=1 blood test
blood lint
blood build --opt 3 --lto thin -o ./deadeye
scripts/package.sh --no-build
codesign --verify --deep --strict --verbose=2 dist/Deadeye.app
plutil -lint dist/Deadeye.app/Contents/Info.plist
./deadeye --help
```

The [package script](scripts/package.sh) normally checks and builds the executable before assembling the bundle. Use `--no-build` only after building it. Pass `--maps "$HOME/Maps"` to include authorized, per-map radar artwork for personal use. The default bundle contains Deadeye’s own artwork and looks for locally installed [map files](docs/guide.md#map-files). Without the correct map assets a fallback screen is expected. The 3D renderer also needs geometry. The bundle is ad hoc signed. Distribution signing and notarization are separate work.

Check that [package.blood](package.blood), [package.lock](package.lock) and the revision in [worker/cache.blood](worker/cache.blood) agree. A dependency update needs a cache compatibility decision and a repeat of the real-file and offline checks. Never edit the package cache to fix a dependency.

## Exercise actual recordings

Use a complete competitive match with a death between player samples. An independent score can be supplied in **starting CT, starting T** order. Omit `DEADEYE_TEST_SCORE` if you do not know the score. The score test then uses its own fixture. Set the expected score only for the recording it came from.

```sh
demo="$HOME/Downloads/match.dem"
export DEADEYE_EXE="$PWD/dist/Deadeye.app/Contents/MacOS/Deadeye"
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_TEST_DEMO="$demo" \
  blood test --release --show-output --timeout 120
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_PACKS_DIR="/path/to/packs" \
  blood test --show-output -k pack
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_PACKS_DIR="/path/to/packs" \
  blood test --show-output -k render3d
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_LIBRARY_BENCH=10000 \
  blood test --release --show-output --timeout 120 -k 'library scale'
scripts/test-drop.sh
scripts/verify-offline.sh "$demo"
scripts/test-interruption.sh "$demo"
sandbox-exec -p '(version 1)(allow default)(deny network*)' \
  env DEADEYE_PACKS_DIR="/path/to/packs" "$DEADEYE_EXE" --fetch-map de_mirage --out "$(mktemp -d)"
```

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
| [Packs](app/pack/pack_tests.blood), [Source 2 worker](worker/s2/s2_tests.blood), [Smoke & Audio](app/smoke_sim.blood) and [Metal 3 renderer](app/render3d_tests.blood) | Postcard & `NADESPK` v5 round-trip and invariant rejection, VPK v2 / VRF v12 / KV3 / LZ4 / meshopt / BC1–BC7 & BC6H / AnimGraph2 / VTEX / physics extraction, shared & compact pack tools, idempotent `DepotDownloader` journal & cancellation, `32³` voxel smoke flood-fill + HE blast holes, spatial audio attenuation/panning, 27 C ABI struct sizes, missing/corrupt fallback, `.m3bin` / `vmidx-*.bin` / `povfin-*.bin` v2 sidecar & VRAM LRU caching, lazy per-weapon `pov-v1.pack` clip loading, and synthetic + real `de_mirage.pack` Metal 3 readbacks (with FP32 Hable tonemap quantization guard). |

[The drop test](scripts/test-drop.m) sends file URLs and a non-file payload through a private pasteboard to the production AppKit bridge on a native window. It checks registration, hit testing and the first responder. It also drains 112 key events inside the test process to check ordering and prevent text input queue overflow. It does not simulate the full Finder gesture. Verify that manually with a disposable copy.

[The offline script](scripts/verify-offline.sh) uses macOS `sandbox-exec` to deny networking to the app and its subprocesses. It imports a nested folder, a duplicate and malformed inputs, tests a wrong rebuild, moves the temporary originals, renders without assets, refuses overwrites and invalid moments, damages only a disposable cache and compares the repaired overview pixel file with the first one. It checks SQLite integrity and source checksums.

[The interruption check](scripts/test-interruption.sh) stops its own batch writer before the catalog insert, tests writer exclusion, allows its parser to finish, kills that test writer and verifies reuse on restart. It checks both a closed database and a populated write-ahead log. It cannot simulate a power failure.

## Rendering and timing

Use an empty test library for UI experiments. Captures include player names. Keep them private. Each `--capture` requires a new, writable PNG path. The command-line importer prints local content keys and scores to standard error.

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

The collection script imports the folder into a temporary library and opens every recording in a fresh process with networking disabled. Omit `--first-death` to open at round one instead of the lead-in to player one’s first death. `--states` runs an additional Blood test on that library before cleanup. It needs the source checkout, compiler and complete competitive matches with deaths between samples. It reconciles the scoreboard with live kills, checks each player sample in the round and seeks to exact deaths, damage, bomb and utility events. See [method and results](docs/performance.md).

## Manual release checklist

1. Launch a new library. Drop a demo from Finder, use the native picker for another, then open a file from Finder with the app already running. A renamed copy leaves the number of matches unchanged.
2. Import a folder in the background. Start playing an existing match. Cancel one job and the remaining queue. Check status counts and retry a canceled file. Quit during a separate test import and check the next launch.
3. Search with **⌘F**. Press Return. Inspect a score, side swap, overtime and equipment. Select a death. Compare **R** and **G** ticks with the tick rate and round start. Inspect a teammate, then press Esc twice and check the original player and library search.
4. Pause and step. Click a timeline mark, scrub, change speed and zoom under the pointer. Switch floors on Nuke. Try sightlines, smoke placement, trades and two same-map recordings. Check a known kill with a flash or smoke. Toggle **V** during playback. Hold and release a free-camera key while paused.
5. Save a bookmark, restart offline, open it from Bookmarks, and check match, player, round and paused tick. Confirm clear and rebuild in the disposable library. Try a wrong file with Locate. Check that saved notes and the original recording remain unchanged.
6. Review the actual captures at each size and inspect a native Retina window. Check focus, long names, missing assets, cluster labels, unclipped clocks and both rosters. A successful layout lint cannot confirm readable artwork or correct interaction.

Quit the test app before archiving or removing the disposable directory. The default personal library lives separately. Use `unset DEADEYE_HOME` before a normal command-line launch.
