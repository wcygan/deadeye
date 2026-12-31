<p align="center">
  <img src="assets/deadeye.png" width="460" alt="Deadeye">
</p>

# Deadeye

Review a Counter-Strike 2 match offline. Pick a death, press Space and watch the five seconds before it. Change the highlighted player to check the spacing, inspect a sightline or switch to a reconstructed 3D view. Save the exact moment with a note.

[User guide](docs/guide.md) · [Metric definitions](docs/metrics.md) · [Spatial evidence](docs/spatial.md) · [3D cameras](docs/perspective.md) · [Performance](docs/performance.md)

## Run on a Mac

Deadeye 0.1.0 is a native Blood application for Apple Silicon. Open `dist/Deadeye.app` if you already have a local build. Drag an uncompressed `.dem` onto the window or press **⌘O** to choose files and folders. A single import opens the match overview from Library or Imports. Importing and the match overview work right away. 2D and 3D replay need a one-time map download, described below. After that, Deadeye works offline, without CS2 or an account.

A new build needs Apple's Command Line Tools, which `xcode-select --install` adds, and Blood 0.0.25. Blood's [installer](https://github.com/anomalyco/blood/blob/HEAD/tools/install/install.sh) checks its download and writes only to `~/.blood`.

```sh
curl -fsSL https://raw.githubusercontent.com/anomalyco/blood/HEAD/tools/install/install.sh -o install-blood.sh
sh install-blood.sh --version 0.0.25
```

Then get Deadeye and build it. The first build downloads its packages and takes a minute or two.

```sh
export PATH="$HOME/.blood/bin:$PATH"
git clone https://github.com/wcygan/deadeye.git
cd deadeye
blood pkg fetch
scripts/package.sh
open dist/Deadeye.app
```

The script builds the optimized executable, creates the icon from the original mark and verifies an ad hoc signature. This is a local build. It has no Developer ID signature or notarization. A matching C23 Vulkan 1.3 backend plus 51 GLSL 4.60 shaders lives under [native/vulkan/](native/vulkan/README.md) (compile-checked on macOS; live Linux/Windows GPU execution and platform packaging remain to be verified on target hardware).

### Download the CS2 maps

2D and 3D replay are drawn from Valve's own maps, players, weapons and sounds, which this repository does not contain. Neither view opens until the match's map is installed.

1. Click **Download CS2 maps** on the Welcome page, in the library, on a locked 2D or 3D page, or in **Settings**. Nothing is downloaded until you do.
2. Deadeye fetches the needed parts of CS2 straight from Valve's public servers with [depotfetch](https://github.com/wcygan/depotfetch), which is built in. Steam does not have to be installed or running, and no account is needed. Every part is checked against Valve's SHA-1.
3. The bar shows progress for the whole download. **Pause** stops it and **Resume download** continues from the data already on disk.

All seven Active Duty maps take about 7 GB of download and 9 GB of disk. Installing needs about 16 GB free, because temporary files are deleted at the end. The open match's map comes first, and its replay opens as soon as that map is ready. If CS2 is installed on the same computer, Deadeye reads its files and skips the download.

From the command line, `--fetch-maps all` or `--fetch-maps de_mirage,de_nuke` does the same. Existing `NADESPK` v5 pack folders still work through `--packs`, `DEADEYE_PACKS_DIR` or **Settings**. Maps found there are not downloaded again. See [supported file layouts](docs/guide.md#map-files).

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

If a [bookmark save fails](docs/guide.md#if-a-save-fails), keep the editor open while you retry. Run `./deadeye --check-library` to [check an existing library](docs/storage.md#check-a-library) without upgrading or repairing it.

## Develop and verify

```sh
blood check
blood test
blood lint
blood build --opt 3 --lto thin -o ./deadeye
./deadeye --help
```

Run `just recovery "$demo"` to exercise interrupted writes, upgrades and restores with a local recording. Use `just soak "$demo"` to check repeated replay in one window. The [full foundations check](TESTING.md#foundations-checks) adds storage controls and a comparison against a reference release.

[Testing](TESTING.md) includes real recordings, screenshots, offline verification, interruption tests and measurements. [Architecture](ARCHITECTURE.md) explains the worker, SQLite library, replay clock and Metal renderer.

[package.blood](package.blood) pins the [Bloodhound library](https://github.com/wcygan/bloodhound/tree/6cba0fa63fd9845cd987d5c258497d90c379999b/lib) by commit. Keep [package.lock](package.lock) with it. A build has no dependency on local checkouts outside this repository.

[Product spec](SPEC.md) · [User stories](STORIES.md) · [Interface guide](design/README.md) · [Original interactive study](design/review.html) · [Implementation plan](PLAN.md)

## License

Released under the [MIT License](LICENSE). Deadeye is an independent project and is not affiliated with or endorsed by Valve Corporation or Counter-Strike 2. No game assets, maps or demos are distributed with this repository.
