# Deadeye implementation plan

The release test is a real, offline review. Find a player, open a death five seconds early, inspect the support angle and reopen a bookmark at its original tick.

## Working end to end

- [x] Study the Deadeye interface prototype, the pinned Bloodhound API and the installed Blood packages.
- [x] Launch a native Metal window with the original mark, render a calibrated radar and route keyboard and pointer input.
- [x] Import through bounded persistent workers, reuse parsed schemas, isolate crashes and upsert each ready group in one SQLite transaction. The [worker checks](scripts/test-workers.sh) cover corrupt files, cancellation, worker loss and relocated copies.
- [x] Refresh outdated replays in the background. Continue past bad recordings, report failed and unchecked files separately after repeated worker or storage failures, and rescan on launch.
- [x] Open a player’s death, replay the lead-in, switch perspective and restore a saved bookmark after restart in the [offline review](scripts/verify-review.py).
- [x] Measure import, seek, playback and live frame costs with the [performance gate](scripts/perf-gate.sh). Expose the replay HUD with **P** and `--perf-hud`. Track measured results and remaining targets in [performance checks](docs/performance.md).
- [x] Persist the library, filters, favorites, resume position and timestamped notes. The packaged app reopened a saved player and exact tick after restart.
- [x] Show [save failures](docs/guide.md#if-a-save-fails), keep rejected bookmark drafts open and distinguish a failed write from a saved change that needs a library reload.
- [x] Check the existing library before upgrades and imports. Provide a [read-only integrity check](docs/storage.md#check-a-library) for the current library or a backup.
- [x] Exercise interrupted schema upgrades, backup restoration, [single-cache removal](docs/guide.md#free-disk-space), repeated replay and populated library timings in the [foundations checks](TESTING.md#foundations-checks).
- [x] Verify player statistics, round boundaries, economy and team identities through side changes. Independent checks covered 4,084 rounds.
- [x] Connect the scoreboard and event list to deterministic playback with exact marker selection, time controls, utility, floor and camera controls.
- [x] Add evidence panels for sightlines, trades, control, movement, utility and engagement patterns, plus 3D tactical overlays (wall-only X-ray outlines, 60 ms bullet tracers, muzzle glows, 3D analysis rays and stacked Name+HP tags). Link opening paths across rounds and recordings.
- [x] Reconstruct native 3D views on the same clock. Keep the library, import and overview available when assets are missing. 2D and 3D require them.
- [x] Read `NADESPK` v5 packs in [Blood](app/pack/) and extract Source 2 assets in the [worker](worker/s2/). Support shared assets, cross-map texture deduplication, compact VPK references and resumable map installation.
- [x] Render [3D replay](docs/perspective.md) with Metal 3, a versioned pipeline archive (`deadeye-m3-v12.metallib`), GPU-driven Hi-Z occlusion, HDR lighting, smoke, scopes, flash effects, animated players and weapons, and spatial audio. Preserve the collision-mesh fallback.
- [x] Load maps in the background and reuse shared assets and up to three cached maps. On Macs with 8 GiB or less, defer speculative 3D loads, use two 16 MiB staging slots for eligible pack reads and trim inactive maps against a 1.5 GiB map budget. Keep the active map even when it exceeds that budget. See [startup profiling](docs/performance.md#profile-metal-startup).
- [x] Implement the [C23 Vulkan 1.3 backend](native/vulkan/) and [GLSL shaders](scripts/compile-vk-shaders.sh). All 47 Blood renderer imports [link](scripts/test-vulkan.sh). Vulkan uses CPU visibility checks, reloads maps on switches and upgrades textures synchronously. Live GPU validation on Linux and Windows remains open.
- [x] Require Valve's CS2 assets for 2D and 3D replay, installed by one download: parallel fetching of only the needed parts with depotfetch, one progress bar with speed and time left, pause and resume, a free-space check, and replay unlocking map by map. The setup panel is shared by the replay pages and Settings, with a strip in the library.
- [x] Port Deadeye v2 UI into native Blood UI: neutral charcoal surface hierarchy with Deadeye Crimson (`#E53E49`) single accent, `48 px` single topbar with standard gear Settings icon, spacious `74 px` Library rows with custom 2-column visual Map Picker (Active Duty incl. Cache) and lightweight Match Actions menu, streamlined Match Overview with high-contrast `FINAL`/half-splits pill and native offline-safe Steam profile picture caching (`app/avatars.blood`, `$DEADEYE_HOME/cache/avatars/<steam_id>.jpg`), CS2LENS-style seamless 2D Replay (monochrome radar, directional teardrops, floating CT/T HP pills, direct `01–24` round strip, single-line scrubber), and JTs-Hud fullscreen edge-to-edge Metal 3 3D Broadcast HUD (bottom-docked 10-player horizontal strip, split-color top scoreboard, mini-radar, `CT VS T` alive counter, and auto-hiding floating playback dock).
- [x] Package and verify an ad hoc signed local macOS application. Check the file picker, Finder launches, keyboard shortcuts, native file-drop destination and offline operation.

## Final verification

- [x] Compare first-frame times with sequential and concurrent loads. Four of five maps improved. All 15 paired renders matched. Swapped geometry and navigation were rejected independently.
- [x] Run the [release checks](TESTING.md#build-and-package), including layout tests, offline review and Retina captures. The [earlier installation checks](TESTING.md#historical-local-verification-for-010) covered clean setup, interruption and resume in an isolated library.
- [x] Complete the [user guide](docs/guide.md), [architecture notes](ARCHITECTURE.md), [measurements](docs/performance.md), [package instructions](README.md#run-on-a-mac) and privacy check. The personal app and review captures remain outside Git.

The C23 Vulkan 1.3 backend (`native/vulkan/`) implements the `deye_m3_*` renderer ABI and compiles cleanly on macOS, while Linux and Windows windowing, packaging and live GPU runtime execution remain to be validated on target hardware. Distribution signing, notarization, publishing and third-party usability testing are outside this local build.
