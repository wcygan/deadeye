<p align="center">
  <img src="assets/deadeye.png" width="460" alt="Deadeye">
</p>

# Deadeye

Review a Counter-Strike 2 match offline. Pick a death, press Space and watch the five seconds before it. Change the highlighted player to check the spacing, inspect a sightline or switch to a reconstructed 3D view. Save the exact moment with a note.

[User guide](docs/guide.md) · [Metric definitions](docs/metrics.md) · [Spatial evidence](docs/spatial.md) · [3D cameras](docs/perspective.md) · [Performance](docs/performance.md)

## Run on a Mac

Deadeye 0.1.0 is a native Blood application for Apple Silicon. Open `dist/Deadeye.app` if you already have a local build. Drag an uncompressed `.dem` onto the window or press **⌘O** to choose files and folders. A single import opens the match overview from Library or Imports. Review works without launching CS2, creating an account or connecting to the network.

For a new build, install Blood 0.0.25 and Xcode Command Line Tools. Run from the repository root. The first dependency fetch needs network access.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood pkg fetch --frozen
scripts/package.sh
open dist/Deadeye.app
```

The script builds the optimized executable, creates the icon from the original mark and verifies an ad hoc signature. This is a local build. It has no Developer ID signature or notarization. A matching C23 Vulkan 1.3 backend plus 51 GLSL 4.60 shaders lives under [native/vulkan/](native/vulkan/README.md) (compile-checked on macOS; live Linux/Windows GPU execution and platform packaging remain to be verified on target hardware).

### Bring local map files (or download on demand)

The repository contains no third-party map artwork, game geometry, `.pack` files or demos. A brand-new Apple Silicon Mac user with no CS2 installation or pre-installed tools can set up full 2D radar + Realistic Metal 3 3D replay directly inside Deadeye:

1. Import any `.dem` and open **3D View** (or **2D Replay**, **Assets**, or **Settings → 3D Assets**).
2. Click **Install DepotDownloader & Download** (explicit opt-in — Deadeye never downloads anything automatically on launch, open, or playback).
3. Deadeye downloads the pinned official `SteamRE/DepotDownloader` `v3.4.0` macOS arm64 release (`30.8 MB`, SHA-256 verified, installed `0700` into `<data_dir>/tools/DepotDownloader`), then streams only the CS2 VPK chunks needed to pack:
   - The map's 3D `NADESPK` v5 pack (`maps-v1/<map>.pack`, e.g. `de_dust2.pack` at `900 MB`)
   - First-time shared packs (`maps-v1/shared/`: `players-v1.pack` `17 MB`, `viewmodel.pack` `269 MB` including shoot/reload/silencer animations, `effects.pack` `67 MB`, and `cues-v2.pack` `9.6 MB` with 51 spatial audio cues)
   - Calibrated 2D radar artwork (`maps/<map>/manifest.json`, `radar_upper.webp`, optional `radar_lower.webp`, and `badge.webp`)
4. Temporary Steam CDN staging files are purged automatically after pack verification, and the active 3D view and 2D radar hot-reload immediately without restarting. Re-running a fetch short-circuits in ~47 ms with zero network calls, and canceling mid-download preserves the `.deadeye-fetching` journal so retry resumes without re-downloading completed chunks.

From the command line you can also run `--install-depot-downloader`, `--fetch-map <map> [--no-external-packs] [--progress-json]`, `--pack-map <map> --vpk-dir <dir> [--compact]`, `--pack-shared --vpk-dir <dir>`, or `--dedup-textures <packs_dir>`. Existing local AWPy assets and read-only `NADESPK` v5 pack folders (`DEADEYE_PACKS_DIR`, `--packs`, or **Settings → 3D map packs**) continue to work as before (pass `--no-external-packs` or `DEADEYE_NO_EXTERNAL_PACKS=1` to disable external folder discovery). See [supported file layouts](docs/guide.md#map-files).

To include an existing, authorized directory of per-map overview artwork in a personal build, pass its parent directory to the packager.

```sh
scripts/package.sh --maps "$HOME/Maps"
```

Keep the resulting bundle private unless you have redistribution rights for those assets.

## Review a fight

1. Click your name in **Overview**, then a row under **Deaths**. Replay pauses at the lead-in.
2. Press **Space** to play, **R** to repeat the lead-in and **G** for the exact event. Press **1–9** or **0** to change focus while the event stays marked.
3. Press **V** to switch between 2D and 3D at the same tick. **P** toggles the [performance overlay](docs/performance.md#replay-timing).
4. Press **B**, add a note and press **Return**. After restarting, press **⌘B** and select the bookmark to restore the player and tick.

Press **⌘/** for shortcuts. [Import and recovery](docs/import.md) and [local storage](docs/storage.md) cover duplicates, moved files, cache rebuilding and backups.

## Develop and verify

```sh
blood check
blood test
blood lint
blood build --opt 3 --lto thin -o ./deadeye
./deadeye --help
```

[Testing](TESTING.md) includes real recordings, screenshots, offline verification, interruption tests and measurements. [Architecture](ARCHITECTURE.md) explains the worker, SQLite library, replay clock and Metal renderer.

[package.blood](package.blood) pins the [Bloodhound library](https://github.com/wcygan/bloodhound/tree/6cba0fa63fd9845cd987d5c258497d90c379999b/lib) by commit. Keep [package.lock](package.lock) with it. A build has no dependency on local checkouts outside this repository.

[Product spec](SPEC.md) · [User stories](STORIES.md) · [Interface guide](design/README.md) · [Original interactive study](design/review.html) · [Implementation plan](PLAN.md)

## License

Released under the [MIT License](LICENSE). Deadeye is an independent project and is not affiliated with or endorsed by Valve Corporation or Counter-Strike 2. No game assets, maps or demos are distributed with this repository.
