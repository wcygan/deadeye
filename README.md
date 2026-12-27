<p align="center">
  <img src="assets/deadeye.png" width="460" alt="Deadeye">
</p>

# Deadeye

Review a Counter-Strike 2 match offline. Pick a death, press Space and watch the five seconds before it. Change the highlighted player to check the spacing, inspect a sightline or switch to a reconstructed 3D view. Save the exact moment with a note.

[User guide](docs/guide.md) · [Metric definitions](docs/metrics.md) · [Spatial evidence](docs/spatial.md) · [3D cameras](docs/perspective.md) · [Performance](docs/performance.md)

## Run on a Mac

Deadeye 0.1.0 is a native Blood application for Apple Silicon. Open `dist/Deadeye.app` if you already have a local build. Drag an uncompressed `.dem` onto the window or press **⌘O** to choose files and folders. A single import opens the match overview from Library or Imports. Review works without launching CS2, creating an account or connecting to the network.

For a new build, install Blood 0.0.19 and Xcode Command Line Tools. Run from the repository root. The first dependency fetch needs network access.

```sh
export PATH="$HOME/.blood/bin:$PATH"
blood pkg fetch --frozen
scripts/package.sh
open dist/Deadeye.app
```

The script builds the optimized executable, creates the icon from the original mark and verifies an ad hoc signature. This is a local build. It has no Developer ID signature or notarization. A matching C23 Vulkan 1.3 backend plus 51 GLSL 4.60 shaders lives under [native/vulkan/](native/vulkan/README.md) (compile-checked on macOS; live Linux/Windows GPU execution and platform packaging remain to be verified on target hardware).

### Bring local map files

The repository contains no third-party map artwork, game geometry, `.pack` files or demos. The app can discover local AWPy assets and read-only `NADESPK` v5 3D map packs (`.pack`). In **Settings**, choose a calibrated radar directory, a 3D map packs folder (`DEADEYE_PACKS_DIR` or `--packs`), a 3D quality tier (`Low`, `Medium`, `High`, or `Ultra`), 3D X-ray outlines, 3D replay audio + volume, and optionally a directory of navigation or collision files. A missing radar leaves the scoreboard, timeline and event lists usable. Realistic 3D uses local `.pack` files (including `--compact` VPK-linked packs) when available and falls back automatically to collision geometry when no `.pack` exists. You can also build map and shared packs from a local CS2 installation (`--pack-map`, `--pack-shared`, `--dedup-textures`) or explicitly fetch a map pack on demand (`--fetch-map`, never triggered automatically on launch or open). See [supported file layouts](docs/guide.md#map-files).

To include an existing, authorized directory of per-map overview artwork in a personal build, pass its parent directory to the packager.

```sh
scripts/package.sh --maps "$HOME/Maps"
```

Keep the resulting bundle private unless you have redistribution rights for those assets.

## Review a fight

1. Click your name in **Overview**, then a row under **Deaths**. Replay pauses at the lead-in.
2. Press **Space** to play, **R** to repeat the lead-in and **G** for the exact event. Press **1–9** or **0** to change focus while the event stays marked.
3. Choose **Analyze → Trade review** to compare the recorded outcome with the available support angles. A clear line cannot establish what anyone perceived.
4. Press **B**, add a note and press **Return**. Reopen it under **Bookmarks** after restarting.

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

[package.blood](package.blood) pins the [Bloodhound library](https://github.com/wcygan/bloodhound/tree/decbcf718b75e3dfe0e8890469e4c755e40cb3fa/lib) by commit. Keep [package.lock](package.lock) with it. A build has no dependency on local checkouts outside this repository.

[Product spec](SPEC.md) · [User stories](STORIES.md) · [Interface guide](design/README.md) · [Original interactive study](design/review.html) · [Implementation plan](PLAN.md)

## License

Released under the [MIT License](LICENSE). Deadeye is an independent project and is not affiliated with or endorsed by Valve Corporation or Counter-Strike 2. No game assets, maps or demos are distributed with this repository.
