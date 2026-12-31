# Review a match in Deadeye

Open **Deadeye.app** on an Apple Silicon Mac. If you have the source checkout, follow the [build instructions](../README.md#run-on-a-mac). Reviews work offline with CS2 closed. The app reads local, uncompressed CS2 `.dem` files.

## Review a match

1. Drop one recording into the **Library** window or press **⌘O** to choose it. In Finder you can also use **Open With → Deadeye**.
2. In **Match Overview**, inspect the final score, half splits, round win strip (`01–24`), and side-by-side CT/T stat tables with player Steam profile pictures (cached locally when online; clean monogram fallback offline).
3. Select a player’s name in **Match Overview** and choose an entry under **Deaths** or **Kills**. Each entry shows the match clock, or the C4 timer after a plant. The replay starts up to five seconds before the event, within the recorded round. Press **Space** to play, **R** to return to the lead-in or **G** to pause on the exact event tick. The play arrow beside a name opens replay directly.
4. In **2D Replay**, scrub the single-line timeline, click any round (`01–24`), click a floating kill-feed row to jump five seconds before an elimination, or select any player on the monochrome radar or floating CT/T HP pills.
5. Press **V** (or switch to **3D** in the segmented control) to jump into the **Fullscreen 3D Broadcast HUD** at the exact same tick and focused player. Move the pointer to the bottom edge or press **H** to reveal the auto-hiding floating playback & camera dock (`Follow`, `Eyes`, `Free`, `X-ray`, speed, mute).
6. Press **B** to bookmark the current tick. Add an optional note and choose **Save bookmark**. After reopening Deadeye, press **⌘B** and select the bookmark. The radar opens paused at the saved tick with the saved player selected when available. The pencil edits the note. Deleting a bookmark requires confirmation.

## Replay performance

Press **P** during replay to show or hide the performance overlay. It shows frame rate, p95 frame interval, hitch count, resident memory and the most recent hitch. The hitch detail separates time spent in the app from UI thread CPU time and, when available, the 3D GPU pass. **Jobs** measures time spent handling requests and worker results, including imports. **Draw** includes time waiting for a drawable. A dash means there was no measurable work in that category. The command-line option `--perf-hud` starts with the overlay enabled. See [performance checks](performance.md#replay-timing) for the measurement boundaries.

## Organize recordings

**Import demo** accepts several files or folders. The folder scan includes subfolders and skips hidden entries and symbolic links. Extract archives first. Active imports show inline inside **Match Library** with live progress and a **Cancel** action. Identical recordings deduplicate cleanly while keeping your original `.dem` files untouched.

Press **⌘F** to search by map, team, player, or filename, and press **Return** to open the top match. Use the **All maps** visual picker (Active Duty maps including Cache) and **Sort** menu to narrow the list. **Page Up**, **Page Down**, **Home** and **End** move through it. Click any row to open **Overview**, or click **…** at the end of a row for the lightweight **Match Actions** menu (`Open Overview`, `Open 2D Replay`, `Open 3D View`, `Show demo in Finder`, `Locate moved demo…`, `Rebuild replay cache`, `Clear replay cache…`, `Remove from library…`).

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

2D and 3D replay need Valve's CS2 files. The first launch opens the **Welcome** page, which gets them. It returns at each launch until you leave it or the maps are installed. Until a match's map is installed, both pages show the setup panel. Importing, the library and the match overview keep working. The same panel is in **Settings**, and the library shows a one-line version.

One download covers every map: the open match's map first, then the rest of the Active Duty pool, then other maps in your library that Valve still ships. Deadeye never starts it by itself.

| State | What you see |
| --- | --- |
| Not installed | **Download CS2 maps**, with the download and disk sizes. |
| Downloading | Valve's photo of each map within seconds, then one progress bar, bytes done and total, speed and time left. With macOS Reduce Motion on, nothing moves except the progress. Each map turns green when it is ready, and the open match starts playing as soon as its map is installed. |
| Paused, interrupted or quit | **Resume download**, also after reopening Deadeye. Data already on disk is checked and kept. |
| Failed | The reason, such as a lost connection or too little disk space, and **Try again**. |
| Map not shipped by Valve | Workshop and retired maps have no replay. The match overview still works. |

If the maps were installed by an older version without photos, **Settings** offers **Download map photos**, about 20 MB.

The download is about 7 GB for seven maps. Installed files take about 9 GB in `<data_dir>/maps-v1/` and `<data_dir>/maps/`. Temporary files in `<data_dir>/depot-staging/` are removed when it finishes. Deadeye checks for enough free space, about 16 GB for a full install, before it starts.

A personal build can also include local radar artwork. Otherwise, Deadeye looks for a `maps` directory in its data folder, then in the app, and can discover existing AWPy releases under `~/.awpy/`. For realistic 3D, Deadeye checks read-only in order: `--packs <dir>`, `DEADEYE_PACKS_DIR`, **Settings → 3D map packs (.pack)**, and `<data_dir>/maps-v1/` (resolving shared packs from `<pack_dir>/shared/` with fallback to `<data_dir>/maps-v1/shared/`). It never looks in other applications' folders. When an external `.mesh` is absent, Deadeye loads the `.pack`’s embedded collider automatically for Follow camera clearance, sightlines and voxel smoke flood-fill. Compact VPK-linked packs (`--compact`) resolve shared textures directly from a local CS2 install at load time. CLI equivalents: `deadeye --fetch-maps <map,map|all> [--maps-dir <dir>] [--packs <dir>] [--no-local-cs2] [--progress-json]`, `deadeye --pack-map <map> --vpk-dir <dir> [--compact]`, `deadeye --pack-shared --vpk-dir <dir>`, and `deadeye --dedup-textures <packs_dir>`. In **Settings**, choose the root containing the files in the table. Changing a path closes the current review. Reopen the match to load the new files. **Reset** returns to discovery.

| Source | What the selected folder should contain, using Mirage as an example |
| --- | --- |
| 3D map packs (`NADESPK` v5) | `de_mirage.pack` plus optional `shared/textures.pack`, `shared/players-v1.pack`, `shared/viewmodel.pack`, `shared/pov-v1.pack`, `shared/effects.pack` and `shared/cues-v2.pack` (read-only; existing compatible pack folders can be pointed to directly). |
| Per-map overview artwork | `de_mirage/manifest.json`, `de_mirage/radar_upper.webp`, optional `badge.webp` and `banner.webp` in the same subfolder. Multilevel maps also use `radar_lower.webp`. |
| AWPy radar | `map_data.json` and `radars/de_mirage.png`. A split map can have a second `_lower.png` image. |
| Navigation and collision | `navs/de_mirage.nav` and `geometry/de_mirage.mesh`, or the corresponding files directly in the selected folder. Other supported formats are listed in [spatial evidence](spatial.md#local-map-files). |

Use assets you are licensed to use, from a trusted local source matching the game version. A per-map manifest supplies `map_name`, `pos_x`, `pos_y`, `scale`, `radar_ref_px` and an optional `z_split`. A picture alone lacks calibration. The app checks recorded positions against the files, but similar map revisions can pass the same checks. Missing or rejected files lock 2D and 3D replay. The match overview stays available.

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

## If a save fails

Check free disk space and write access to the [Deadeye data folder](storage.md). Use the warning to decide what to do next.

- **Bookmark not saved.** Keep the editor open. Your text is still there. Choose **Try again** after fixing the problem.
- **Change saved. The library could not refresh.** Choose **Reload library** to see the saved change. You don't need to submit it again.
- **Some settings could not be saved.** Choose **Try again** to save the current settings.
- **Session or replay position.** Deadeye retries automatically. Pause playback to let it save the current position.

If Deadeye warns you while quitting, review the unsaved changes. Choose **Try Again** when offered. **Quit Anyway** can lose unsaved work.

If the library won't open, [check the database](storage.md#check-a-library) before restoring a backup. Rebuilding a replay cache cannot recover lost notes.

## Free disk space

1. Open **Settings → Local Folders & Storage**. Use the refresh button to measure the library, replay caches and local maps again. **Show in Finder** opens Deadeye’s data folder.
2. Under **Largest replay caches**, choose **Review** for one match. You can also choose **… → Clear replay cache…** from a library row.
3. Check the match and size. Deadeye verifies the original recording before offering **Clear cache**. Confirm to remove just that replay cache. The recording, library entry and bookmarks stay in place.

If you see **Cache protected**, check that the original demo is readable and unchanged. If it moved, choose **… → Locate moved demo…** in the library and select the original file. Then try again.

## Repair a review

Use **…** at the end of a library row. **Rebuild replay cache** repairs missing or damaged derived data. **Remove from library…** removes the entry, its notes and replay cache after confirmation. The original demo stays in place.

If an import fails, click **Show** in the library’s failed imports bar to see the reason for each file. Fix the problem, then choose **Try again** or **Try all again**. After restarting Deadeye, import those files again.

After an update, Deadeye rebuilds outdated replays while you browse. It waits during playback, imports and map downloads. The library heading shows how many replay updates failed. If an individual recording fails, Deadeye continues with the others. After three consecutive worker or storage failures it stops and shows how many replays failed and how many remain unchecked. Check free space and folder permissions, then reopen Deadeye to retry outdated replays. To check a particular match, open it or choose **… → Rebuild replay cache** to retry and see any error. If a replay is updating, wait for it to finish before clearing or removing it.

If a recording appears incomplete, wait for the download or copy to finish and retry. After an interrupted import, reopen Deadeye and import the same file again. See [import recovery](import.md) and [backups and storage](storage.md).
