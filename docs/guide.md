# Review a match in Deadeye

Open **Deadeye.app** on an Apple Silicon Mac. If you have the source checkout, follow the [build instructions](../README.md#run-on-a-mac). Reviews work offline with CS2 closed. The app reads local, uncompressed CS2 `.dem` files.

## Find your first death

1. Drop one recording into the **Library** window or press **⌘O** to choose it. In Finder you can also use **Open With → Deadeye**. Wait for **Overview** to show the final score.
2. Click your name in either team table. Choose **Deaths** and click an event. Deadeye opens **2D Replay** paused five seconds before the death, or at round start if there is less footage.
3. Press **Space** to watch the approach. The header identifies the selected fight. The apricot band on the timeline runs from the lead-in to the event.
4. Press **R** to repeat the approach. Click a teammate, then press **G**. The tick now matches the death exactly, even if it falls between player samples. Selecting another player leaves the original event marked.
5. Press **B** to save the current tick and focused player. Add an optional note, such as “Check the gap from short,” and press **Return**. Open **Bookmarks** to return to it later, even after restarting.
6. Press **Esc** to close an open tool or dialog, then go back. Back restores your original player and event list. Choose **Overview** directly to keep the player you were inspecting instead.

## Organize recordings

**Import demo** accepts several files or folders. The folder scan includes subfolders and skips hidden entries and symbolic links. Extract archives first. A single import opens automatically from Library or Imports. If a review is already open, you can keep watching while another demo imports.

**Imports** shows this session’s attempts. The current file stays above the list. Percentages mark parsing stages. Use **Show current** to find it in the list, **Cancel file** to skip it or **Cancel remaining** to stop the batch. **Retry** queues a fresh attempt. Completed recordings stay in the library. An identical file updates its location while preserving favorites and notes.

Press **⌘F** and type terms such as `mirage 2026-09` or a team and player. Each term can match a different part of a row, including the filename. Press **Return** to open the first result. The date comes from the file’s modification time. It can differ from match day. Use the star for favorites, the map menu to narrow the list and **Sort by** for recently reviewed matches, map, file date or round count. Settings and library filters survive a normal quit.

Click a match for Overview or choose **Replay** or **Resume** to go straight to its last review position. Bookmarks restore a specific point even after the resume position moves. The pencil changes a note's text. The trash button asks before removing the bookmark.

## Read the match

The scoreboard keeps team identities together through halftime and overtime. The small colored bars below the round numbers show the winning side. Click a round to start replay at its live start. Turn on **Play freeze time** in Settings to begin with the buy phase. **Economy** compares the two teams’ equipment at each round start. Click a row to review it. **Metrics** explains the columns. A partial result counts only confirmed points. A dash means the statistic is unavailable or has no valid denominator. See [metric definitions and round rules](metrics.md).

**Deaths**, **Kills** and **Utility** follow the selected player. **Bomb** lists the match’s bomb events. In replay, choose **Round events** beneath the right roster to see combat and objective events or individual flash victims, smoke blooms and fires. Click a row for the lead-in or its tick for the event itself.

### Read the radar

- Blue circles are CTs. Gold squares are Ts. Numbers match the roster, wedges show facing and an apricot ring marks focus. Click a marker, the name beside it or a roster row to change focus. If players overlap, the selected name gets priority. Press **N** to hide the other names.
- A cross marks a death at a known position. Missing samples and positions stay unknown. An up or down arrow beside a player points to another floor. Use **L** to switch levels. Selecting a player or following them can switch floors automatically. A manual floor choice holds until you enable Follow or re-enable automatic floor selection.
- **F** follows the focused player. Drag to pan, scroll to zoom around the pointer, and press **C** to return to a fitted view. Turn names or grenade trails on or off in **Settings**.
- The roster shows health, armor, active weapon and cash. The focus panel shows carried weapons and grenades. **C4** indicates a carrier or known bomb location. A dropped position may be the carrier’s position at release. A flash adds a light ring. Gray smoke and orange fire show estimated coverage and remaining seconds.
- The top clock counts down freeze time, the live round or the bomb fuse. Event times count from freeze end. If server durations are unavailable, the clock assumes 115 seconds for a round and 40 for the fuse. The recorded results and event ticks decide what happened.

Hover over the timeline for a preview. Click a marker to snap to it, or drag to scrub freely, including into freeze time. Team-colored marks identify kills, green marks identify bookmarks, red marks show bomb actions and the small dots mark smoke, fire and flash effects. Choose a speed from **0.25×** to **4×**. Movement can be smoothed during playback. Pausing or seeking resolves the last available sample plus intervening events.

## Investigate a decision

Open **Analyze** on the radar. Select a tool and inspect the figures alongside the drawing. Closing the panel keeps its layer visible. Use **Clear layer** or the × beside the layer name to remove it.

| Question | What to inspect |
| --- | --- |
| Who was close enough to help? | **Movement trails** draws up to five seconds of recorded movement. **Sightlines** gives the closest teammate, distance, a possible route and a 90° view cone. Check for flashes, smoke, different floors and blocked lines. |
| Was the death traded? | Open a death, then **Trade review**. It starts one tick before the loss. Compare the killer’s recorded fate with the support lines at the displayed tick. A route is an estimate. A line through open space cannot establish perception or reaction time. |
| Which approach was open? | **Vision control** estimates coverage at navigation area centers. **Reachability** estimates arrival over walkable links. Both summarize the whole mesh, including other floors. |
| Did we repeat the same start? | **Opening routes** aligns up to 15 seconds from freeze end. Pick CT or T, use the arrows for the dashed comparison round, or open **Same match** to choose another recording on this map. Check the score, file date, filename and game build in the picker. The same map name can cover different layouts. Select a name to watch the original route. **Swap** exchanges the two rounds. |
| Where did fights recur? | **Death locations** groups victims’ positions. **Kill positions** groups attackers’ positions. Select a spot, then follow the listed evidence back to the tick. These counts have no adjustment for how long anyone spent there. |
| When was this smoke thrown? | In **Smoke placement**, select a cluster. Use **Throw** and **Bloom** when both are recorded. **Lead-in** starts before release when the throw is known. A circle estimates coverage and cannot reconstruct gaps in smoke. |

The information button beside the map shows the recording and map sources. Consult [spatial evidence](spatial.md) for inputs, assumptions and limits. Decide what the player could reasonably have known by watching the sequence.

## Switch to 3D

Press **V** to keep the player, tick and playback state while changing views. **Follow** orbits a player. **Eyes** reconstructs a living player’s viewpoint. **Free** lets you fly independently while paused or playing. Drag to look around in Follow or Free. Use **WASD** to move in Free and **Q/E** to descend or rise. Press **C** to reset the current camera.

When a matching `NADESPK` v5 map `.pack` is available, Deadeye renders realistic CS2 3D on Metal 3 with PBR map materials, lightmaps, skybox, shadows, skinned CT and T agents carrying held third-person weapons, a first-person weapon viewmodel (with shoot, reload and draw animations plus `pov-v1.pack` finish lookup), CS2 sniper/rifle scope overlays with zoom FOV, first-person flashbang whiteout, `32³` voxel flood-filled volumetric smoke clouds with HE blast holes, fire flipbooks, 60 ms bullet tracers and muzzle glows, and physical Retina resolution (look for the **Realistic 3D** label at the bottom of the viewport). Press **X** (or use the toolbar / **Settings**) to toggle wall-only **3D X-ray outlines**, press **N** to toggle stacked floating **3D Name + HP tags** in Follow and Free, and activate **Sightlines**, **Trade review** or **Movement trails** under **Analyze** to project 3D tactical rays directly into the scene. When `shared/cues-v2.pack` is present, interactive 1× playback also plays distance-attenuated, stereo-panned 3D replay audio; press **M** to mute or adjust volume in **Settings**. Choose **Low**, **Medium**, **High** (default) or **Ultra** under **Settings → 3D rendering quality** (or pass `--quality`). If no `.pack` is installed for a map, Deadeye automatically falls back to static collision surfaces. Moving doors, destructible objects, weapon recoil and actual player vision may still differ from live CS2. See [3D cameras](perspective.md).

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
| **⌘1** through **⌘6** | Library, Bookmarks, Imports, Overview, 2D Replay, 3D View |
| **Tab**, **Shift Tab**, **Return**, **Esc** | Focus next or previous control, activate or save, close or go back |
| **1–9**, **0** | Focus slots 1 through 10 |
| **Space**, **←**, **→** | Play or pause, move five seconds within the round |
| **Shift ←**, **Shift →** or **,**, **.** | Step to the previous or next player sample |
| **[**, **]**, **R**, **G** | Previous or next marker this round, lead-in, exact event |
| **↑**, **↓**, **Home** | Previous round, next round, restart round |
| **F**, **N**, **L**, **A**, **V** | Follow, names (and 3D Name+HP tags), level, analysis, change view |
| **X**, **M** | Toggle 3D X-ray outlines, mute/unmute 3D replay audio |
| **−**, **=**, **C** | Zoom out, zoom in, reset view |
| **B**, **Return** | Bookmark and save |
| **⌃⌘F**, **⌘Q** | Full screen, quit |

## Repair a review

Use **…** at the end of a library row. **Locate demo** checks the recording before updating its path. **Rebuild cache** repairs missing, outdated or damaged derived data. **Clear cache** frees space and keeps the match and bookmarks. **Remove from library** removes the entry, its notes and replay cache after confirmation. All four actions leave the original demo intact.

If a recording appears incomplete, wait for the download or copy to finish and retry. After an interrupted import, reopen Deadeye and import the same file again. See [import recovery](import.md) and [backups and storage](storage.md).
