# Review a match in Deadeye

Open **Deadeye.app** on an Apple Silicon Mac. If you have the source checkout, follow the [build instructions](../README.md#run-on-a-mac). Reviews work offline with CS2 closed. The app reads local, uncompressed CS2 `.dem` files.

## Review a match

1. Drop one recording into the **Library** window or press **⌘O** to choose it. In Finder you can also use **Open With → Deadeye**.
2. In **Match Overview**, inspect the final score, half splits, round win strip (`01–24`), and side-by-side CT/T stat tables with player Steam profile pictures (cached locally when online; clean monogram fallback offline).
3. Select a player’s name in **Match Overview** and choose an entry under **Deaths** or **Kills**. The replay starts up to five seconds before the event, within the recorded round. Press **Space** to play, **R** to return to the lead-in or **G** to pause on the exact event tick. The play arrow beside a name opens replay directly.
4. In **2D Replay**, scrub the single-line timeline, click any round (`01–24`), click a floating kill-feed row to jump five seconds before an elimination, or select any player on the monochrome radar or floating CT/T HP pills.
5. Press **V** (or switch to **3D** in the segmented control) to jump into the **Fullscreen 3D Broadcast HUD** at the exact same tick and focused player. Move the pointer to the bottom edge or press **H** to reveal the auto-hiding floating playback & camera dock (`Follow`, `Eyes`, `Free`, `X-ray`, speed, mute).
6. Press **B** to bookmark the current tick. Add an optional note and choose **Save bookmark**. After reopening Deadeye, press **⌘B** and select the bookmark. The radar opens paused at the saved tick with the saved player selected when available. The pencil edits the note. Deleting a bookmark requires confirmation.

## Replay performance

Press **P** during replay to show or hide the performance overlay. It shows frame rate, p95 frame interval, hitch count, resident memory and the most recent hitch. The hitch detail separates time spent in the app from UI thread CPU time and, when available, the 3D GPU pass. **Jobs** measures time spent handling requests and worker results, including imports. **Draw** includes time waiting for a drawable. A dash means there was no measurable work in that category. The command-line option `--perf-hud` starts with the overlay enabled. See [performance checks](performance.md#replay-timing) for the measurement boundaries.

## Organize recordings

**Import demo** accepts several files or folders. The folder scan includes subfolders and skips hidden entries and symbolic links. Extract archives first. Active imports show inline inside **Match Library** with live progress and a **Cancel** action. Identical recordings deduplicate cleanly while keeping your original `.dem` files untouched.

Press **⌘F** to search by map, team, player, or filename, and press **Return** to open the top match. Use the **All maps** visual picker (Active Duty maps including Cache) and **Sort** menu to narrow the list. Click any row to open **Overview**, or click **…** at the end of a row for the lightweight **Match Actions** menu (`Open Overview`, `Open 2D Replay`, `Open 3D View`, `Show demo in Finder`, `Locate moved demo…`, `Rebuild replay cache`, `Clear replay cache…`, `Remove from library…`).

## Read 2D Replay & Fullscreen 3D

### 2D Replay (CS2LENS layout)

- Seamless matte charcoal canvas with a hanging centered round clock pill (`00:58`) and a frameless monochrome radar so player markers pop cleanly.
- Blue circles with white directional pointers are CTs; gold squares with white directional pointers are Ts. Click a marker, its colored pill nametag, or a floating roster pill to focus that player. Press **N** to toggle nametags, **Z**/scroll to zoom, and **C** to reset the view.
- Floating CT (left) and T (right) rosters show proportional HP bars, cash, armor, active weapon, and utility/kit/C4 indicators.
- Click any round (`01–24`) directly in the horizontal round strip, or drag/hover the single-line scrubber beneath it. Click `x1` to cycle playback speeds (`0.25×`–`4×`).

### Fullscreen 3D View (JTs-Hud Broadcast HUD)

- Edge-to-edge Metal 3 3D viewport with realistic CS2 PBR materials, lightmaps, skybox, shadows, skinned agents, animated first-person weapon viewmodels, sniper scope overlays, volumetric voxel smoke with HE blast holes, bullet tracers, and spatialized CoreAudio cues.
- Floating broadcast HUD: quiet top-left nav pill (`< Overview | 2D | 3D ⚙`), top-left frameless mini-radar, top-center split-color scoreboard + C4 status pill, top-right `CT VS T` alive counter + killfeed, and a bottom-docked 10-player horizontal strip + centered focused player bar with cached Steam profile pictures.
- Hover near the bottom edge (or press **H**) to reveal the auto-hiding floating playback dock (`R#`, scrubber, Play/Pause, `−5s/+5s`, `X-ray`, `Follow | Eyes | Free`, speed, and mute). Press **X** to toggle 3D X-ray outlines, **N** to toggle 3D Name+HP tags, and **WASD / Q E** in Free camera mode.

## Map files

A brand-new Mac user does not need CS2 installed or any pre-installed tools. Deadeye never downloads anything automatically on launch, open, or playback. When a map's 3D pack or radar is missing, **3D View**, **2D Replay**, the **Assets** (`i`) dialog, and **Settings → 3D Assets** offer an explicit guided setup card:

1. **Prerequisite bootstrap (first time only):** If `DepotDownloader` is not found (`DEADEYE_DEPOT_BIN`, `<data_dir>/tools/DepotDownloader`, or `$PATH`) and no local Steam CS2 install exists, clicking **Install DepotDownloader & Download** downloads the pinned `SteamRE/DepotDownloader` `v3.4.0` macOS arm64 archive (`30.8 MB`), verifies its SHA-256 digest, installs the binary atomically (`0700`) under `<data_dir>/tools/DepotDownloader`, and checks `--version` (~2.3 s).
2. **Guided download & live progress:** Deadeye runs a 5-step resumable anonymous Steam VPK fetch (`index` → `map & radar chunks` → first-time `shared chunks` → `pack` → `verify`) with a live progress bar, byte counter, and **Cancel** button (resumable via `.deadeye-fetching` without re-downloading completed chunks). On completion, temporary staging is purged and Deadeye hot-reloads the active 3D view, 2D radar, and spatial audio without restarting.
3. **Installed footprint (Dust II first-time example):** `maps-v1/de_dust2.pack` (`900 MB`), `maps-v1/shared/players-v1.pack` (`17 MB`), `maps-v1/shared/viewmodel.pack` (`269 MB` with shoot, reload, draw, and silencer animations), `maps-v1/shared/effects.pack` (`67 MB`), `maps-v1/shared/cues-v2.pack` (`9.6 MB`, 51 spatial cues), and `maps/de_dust2/` (`manifest.json`, `radar_upper.webp`, `badge.webp` — `180 KB`). Subsequent maps reuse all four shared packs. Manage or delete managed map packs under **Settings → 3D Assets**.

A personal build can also include local radar artwork. Otherwise, Deadeye looks for a `maps` directory in its data folder, then in the app, and can discover existing AWPy releases under `~/.awpy/`. For realistic 3D, Deadeye checks read-only in order: `--packs <dir>`, `DEADEYE_PACKS_DIR`, **Settings → 3D map packs (.pack)**, and `<data_dir>/maps-v1/` (resolving shared packs from `<pack_dir>/shared/` with fallback to `<data_dir>/maps-v1/shared/`; set `--no-external-packs` or `DEADEYE_NO_EXTERNAL_PACKS=1` to isolate strictly to Deadeye's own data directory). When an external `.mesh` is absent, Deadeye loads the `.pack`’s embedded collider automatically for Follow camera clearance, sightlines and voxel smoke flood-fill. Compact VPK-linked packs (`--compact`) resolve shared textures directly from a local CS2 install at load time. CLI equivalents: `deadeye --install-depot-downloader`, `deadeye --fetch-map <map> [--maps-dir <dir>] [--no-external-packs] [--progress-json]`, `deadeye --pack-map <map> --vpk-dir <dir> [--compact]`, `deadeye --pack-shared --vpk-dir <dir>`, and `deadeye --dedup-textures <packs_dir>`. In **Settings**, choose the root containing the files in the table. Changing a path closes the current review. Reopen the match to load the new files. **Reset** returns to discovery.

| Source | What the selected folder should contain, using Mirage as an example |
| --- | --- |
| 3D map packs (`NADESPK` v5) | `de_mirage.pack` plus optional `shared/textures.pack`, `shared/players-v1.pack`, `shared/viewmodel.pack`, `shared/pov-v1.pack`, `shared/effects.pack` and `shared/cues-v2.pack` (read-only; existing compatible pack folders can be pointed to directly). |
| Per-map overview artwork | `de_mirage/manifest.json`, `de_mirage/radar_upper.webp`, optional `badge.webp` and `banner.webp` in the same subfolder. Multilevel maps also use `radar_lower.webp`. |
| AWPy radar | `map_data.json` and `radars/de_mirage.png`. A split map can have a second `_lower.png` image. |
| Navigation and collision | `navs/de_mirage.nav` and `geometry/de_mirage.mesh`, or the corresponding files directly in the selected folder. Other supported formats are listed in [spatial evidence](spatial.md#local-map-files). |

Use assets you are licensed to use, from a trusted local source matching the game version. A per-map manifest supplies `map_name`, `pos_x`, `pos_y`, `scale`, `radar_ref_px` and an optional `z_split`. A picture alone lacks calibration. The app checks recorded positions against the files, but similar map revisions can pass the same checks. Missing or rejected layers leave the rest of the review available.

## Keyboard reference

| Keys | Action |
| --- | --- |
| **⌘O**, **⌘F**, **⌘,**, **⌘/** | Import, search, settings, shortcut guide |
| **⌘1** through **⌘4** | Library, Overview, 2D Replay, 3D View |
| **Tab**, **Shift Tab**, **Return**, **Esc** | Focus next or previous control, activate, close or go back |
| **B**, **⌘B** | Bookmark the current tick, open saved bookmarks |
| **R**, **G** | Return to the lead-in or exact tick for the selected event |
| **P** | Toggle replay performance overlay |
| **1–9**, **0** | Focus slots 1 through 10 |
| **Space**, **←**, **→** | Play or pause, move five seconds within the round |
| **Shift ←**, **Shift →** or **,**, **.** | Step to the previous or next player sample |
| **↑**, **↓**, **Home** | Previous round, next round, restart round |
| **N**, **L**, **V**, **H** | Names (and 3D Name+HP tags), floor level, switch 2D/3D, toggle 3D playback dock |
| **X**, **M** | Toggle 3D X-ray outlines, mute/unmute replay audio |
| **−**, **=**, **C** | Zoom out, zoom in, reset view |
| **⌃⌘F**, **⌘Q** | Full screen, quit |

## Repair a review

Use **…** at the end of a library row. **Locate demo** checks the recording before updating its path. **Rebuild cache** repairs missing, outdated or damaged derived data. **Clear cache** frees space and keeps the match and bookmarks. **Remove from library** removes the entry, its notes and replay cache after confirmation. All four actions leave the original demo intact.

If a recording appears incomplete, wait for the download or copy to finish and retry. After an interrupted import, reopen Deadeye and import the same file again. See [import recovery](import.md) and [backups and storage](storage.md).
