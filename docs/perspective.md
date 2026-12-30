# Reviewing a round in 3D

Use 3D to check the height of cover, the angle of an approach or the timing of a smoke. Switch back to the radar to see both teams. Both views use the same round, tick, player selection and playback state.

Deadeye supports two 3D backends on the same tick clock and camera model:

- **Realistic 3D (Metal 3 + `NADESPK` v5 `.pack`)**: Active automatically when a matching `<map>.pack` is found via `--packs`, `DEADEYE_PACKS_DIR`, **Settings → 3D map packs**, or `<data_dir>/maps-v1/` (including `--compact` VPK-linked packs resolved from a local CS2 install). Renders PBR CS2 map surfaces across all eight shading families, lightmaps, 3D skybox, moving sun shadows, skinned CT (`ctm_sas`) and T (`tm_phoenix`) agents with third-person held weapons and a subtle grazing apricot Fresnel focus rim, lazy first-person weapon viewmodels (with shoot/reload/draw animations and `pov-v1.pack` finish lookup), CS2 sniper/rifle scope overlays with zoom FOV, first-person flashbang whiteout, wall-only 3D X-ray outlines (`X` / `--xray`), 60 ms bullet tracers and muzzle glows, 3D tactical analysis rays (`sight`, `trades`, `trails`), stacked floating 3D Name+HP tags (`N`), `32³` voxel flood-filled volumetric smoke with HE blast-hole carving, fire flipbooks, spatialized CoreAudio replay cues (`shared/cues-v2.pack`, `M` to mute), and FP32 Hable tonemapping with a 32³ LUT. When no external `.mesh` is present, Deadeye loads the `.pack`’s embedded `AWMH` v1 collider for Follow wall-clearance, sightlines and smoke flood-fill.
- **Collision-mesh fallback**: 3D opens only when the map's `.pack` is installed. If that pack cannot be loaded, Deadeye falls back to the static collision-mesh renderer (`app/perspective.blood` + `native/perspective.m`). Check [the map file requirements and version limits](spatial.md) if geometry is also missing. 2D replay does not use either renderer. Neither renderer makes network requests during launch, open or playback; optional map/shared packing (`--pack-map`, `--pack-shared`, `--dedup-textures`) and explicit on-demand downloading (`--fetch-maps`) run only when explicitly requested.

## Choose a camera

Press `V` during replay to switch between the radar and 3D. Use `⌘5` for the radar or `⌘6` for 3D. Press `-` or `=` to zoom and `C` to reset the current camera. In Free, `W` and `S` move along the viewing direction, `A` and `D` move sideways, and `Q` and `E` move down and up.

| View | How it moves | What to watch for |
| --- | --- | --- |
| Follow | Tracks the selected player. Drag to orbit. Zoom changes the distance. | The camera stays on the player's side of walls and barred openings, and keeps a small gap from the walls beside it. Near a wall it moves closer or raises the viewing angle. It hides the body if the camera would be inside it. |
| First person | Looks along the selected player's recorded yaw and pitch. Zoom magnifies the view. | Requires a living player and valid position and angles. Seek back before a death to review the approach. |
| Free | Starts at the selected player's eye point. Drag to turn. Move independently while paused or playing. | You can pass through walls. Press `C` to return to the selected player's position. |

## Read the scene

- CT players wear blue and have circular markers. T players wear gold and have square markers. The apricot outline marks the selection. An X marks a dead player when a position is available.
- A red pack marks the carrier, a dropped bomb or a planted bomb. A red ring identifies a plant. A white visor and a light wash in first person indicate flash time.
- Grenade trails stop at the selected tick and include up to 128 recorded points. They do not predict where a grenade will land. Smoke clouds and orange fire zones appear during their recorded intervals. Their shapes use the [spatial estimates](spatial.md), with procedural motion tied to demo time.
- The neutral surfaces are the available static mesh. Thin objects, doors, breakables, material opacity, smoke holes and fire propagation may differ from the match. Mesh versions can differ even when filenames agree.

The first-person camera is a reconstruction. It starts 64 world units above the feet when standing and 46 when crouched. At the default zoom it uses a 90° horizontal field of view at 4:3 and preserves the vertical field when the viewport changes; when the demo records a scoped sniper or rifle (`zoom_level`), Eyes switches to the matching CS2 scope FOV (`40°`/`10°` on AWP/SSG08/auto-snipers, `45°` on AUG/SG553) and renders the sniper scope lens while hiding the hipfire reticle and viewmodel. Playback can interpolate between samples. The reticle, poses, lighting, scope overlay and flash wash are visual aids. They cannot establish what someone perceived, their exact crosshair settings or weapon recoil.

## Rendering and bounds

**Realistic 3D (`app/render3d.blood` + `native/metal/`).** [app/render3d.blood](../app/render3d.blood) decodes `NADESPK` v5 containers (`app/pack/`) zero-copy via `ReadMap` (caching flat GPU-ready metadata in `<data_dir>/cache/*.m3bin`, `vmidx-*.bin`, and `povfin-*.bin` v2 at `4.2 KB` via [app/render3d_cache.blood](../app/render3d_cache.blood), keeping shared assets persistent across map switches via `DEYE_M3_SHARED_TEX_FLAG`, and keeping up to 3 maps hot in a VRAM LRU cache for `0.28 ms` match switches). Interactive 3D prepares uncached maps on the background `world3d_work` lane and uploads full mip-0 textures upfront in a single batch (progressive mip-2→0 streaming remains available as an optional mode). Each frame performs CPU AABB frustum culling, evaluates AnimGraph2 bone poses continuously at `tick + subtick` (with stateless snapshot-derived weapon equip/reload timing so POV switches and seeks never trigger spurious draw animations), runs deterministic `32³` voxel smoke flood-fill + HE blast carving ([app/smoke_sim.blood](../app/smoke_sim.blood)), and submits staged frame data across a narrow C ABI (`deye_m3_*`) to [native/metal/](../native/metal/m3_context.m). In interactive windows, `begin_world3d` starts Metal 3 work before Blood UI scene construction so CPU layout overlaps GPU execution before `finish_world3d` binds the finished frame. The 6-pass Apple Silicon Metal 3 TBDR pipeline runs:

1. **Tightened moving sun shadow map** for dynamic actors (with third-person held weapons omitted from shadow maps beyond actor silhouettes).
2. **Depth + normal prepass** with `[[invariant]]` clip positions, hardware MSAA depth resolve directly into `depth2d<float>` (eliminating the separate `resolvedDepth` pass), and 2-pass SPD Hi-Z pyramid reduction driving GPU-driven `MTLIndirectCommandBuffer` occlusion culling.
3. **Screen-space ambient occlusion (XeGTAO)** in FP16 (`half`) at half resolution on Retina displays (`> 1920 × 1200`) with a 13-tap diamond cross-bilateral denoise.
4. **Forward PBR + half-res sky-after-opaque**: GPU-driven `MTLIndirectCommandBuffer` draws (`WorldRes` fragment argument buffer) across all 8 CS2 shading families, zero-copy `mmap` GPU uploads (`begin_upload`/`end_upload`) into 64 MiB `MTLStorageModePrivate` `MTLHeap` slabs (`useHeaps:`), `max_tex_dim=1024` mip-0 capping on Low/Medium, skinned agents with third-person held weapons, lazy per-weapon POV viewmodels + `pov-v1.pack` `draw`/`shoot`/`reload`/`lookat` clips (loaded only on first `Eyes` frame), and half-res 1× sky/3D skybox drawn after opaque geometry at `depth == 0.0`.
5. **Volumetric 32³ flood-filled smoke (with HE blast holes), fire flipbooks, 60 ms bullet tracers, muzzle glows, 3D analysis rays, wall-only X-ray outlines and translucents**.
6. **Fused single-TG exposure + 3-dispatch 13-tap Karis/Jimenez `RG11B10Float` bloom + FP32 Hable tonemapping, 32³ LUT, 8-neighbor T-junction sky-pinhole suppression, flashbang whiteout and CS2 sniper scope overlay** into the presented BGRA8 external texture.

Compiled shaders cache to `deadeye-m3-v9.metallib` (**69 PSOs**, compiled in parallel across 4 P-core groups) inside `<data_dir>/shaders/`. Quality tiers (`Low`, `Medium`, `High` default, `Ultra`) scale MSAA (`1×` on Low/Medium, `4×` memoryless on High/Ultra), `max_tex_dim` (`1024` on Low/Medium, uncapped on High/Ultra), XeGTAO, shadow resolution and volumetric steps. Both map and shared pack `mmap`s close immediately after GPU upload completes. For Linux and Windows, [native/vulkan/](../native/vulkan/README.md) implements the same `deye_m3_*` C ABI in C23 with 51 GLSL 4.60 shaders (`scripts/compile-vk-shaders.sh`, compile-checked on macOS and awaiting live runtime validation on Linux/Windows GPUs).

**Collision-mesh fallback (`app/perspective.blood` + `native/perspective.m`).** [Blood](../app/perspective.blood) builds a view and a small dynamic scene from the [playback frame](../app/playback.blood). The tick controls walking, smoke and fire animation. Camera reconstruction and shading have no playback history. The Blood UI package presents either renderer's output zero-copy as an external Metal texture (`sh.bind_external`). Interactive startup warms up shaders on a background queue. Changing the match or closing the window releases per-window GPU resources.

Both renderers size the 3D texture in physical display pixels (`sh.pixel_size()` / `sh.ui_scale()`), capping the longest edge at 4,096 pixels. They reject invalid indices, nonfinite map points, more than 64 players or more than 128 simultaneous utility effects. Missing samples suppress individual actors. Missing data for a dependent camera makes that view unavailable.

## Reproduce the checks

Run these commands from the repository root on macOS.

```sh
blood test -k perspective
blood test -k render3d
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_PACKS_DIR="/path/to/packs" \
  blood test --show-output -k pack
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_PACKS_DIR="/path/to/packs" \
  blood test --show-output -k render3d
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_TEST_DEMO="/path/to/match.dem" \
  blood test --engine native --release --timeout 90 --show-output -k 'perspective benchmark'
```

The [realistic 3D tests](../app/render3d_tests.blood) verify all 27 C ABI struct sizes against `native/metal/m3_types.h`, coordinate transforms and post-processing math, graceful fallback on missing/corrupt packs, synthetic `NADESPK` v5 Metal 3 readbacks, and (with `DEADEYE_PACKS_DIR`) real `de_mirage.pack` Metal 3 readbacks. The [collision-mesh tests](../app/perspective_tests.blood) cover camera axes, crouching, wall clearance, missing samples, death, independent movement, utility, mesh validation, texture release and Retina rendering. A Metal readback compares pixels across Follow → First person → Follow, then verifies that smoke and fire each change the rendered scene. A separate pixel test puts another player behind a wall, verifies a byte-for-byte match with the empty lane, then moves that player in front of the wall and verifies that the image changes.

## Reference measurements

### Realistic 3D (Metal 3, `--opt 3 --lto thin`)

**Baseline `deadeye-m3-v6.metallib` pass.** Measured on an Apple M5 Max (40-core GPU, macOS 26.5.2, Blood 0.0.19) with `./deadeye --packs /path/to/packs --page world --camera follow --retina --benchmark 60` (`deadeye-m3-v6.metallib` + `.m3bin` warm). `playback_submit` includes the Blood UI offscreen present (`~1.60 ms` at `2880 × 1800`).

| Map and resolution | Quality | Warm first frame | Seek submit p50 / p95 (max) | Playback submit p50 / p95 | Playback complete p50 / p95 | Peak RSS | Peak footprint |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mirage `2880 × 1800` Retina | High | 326.5 ms | 4.17 / 6.85 ms (8.20) | 3.47 / 4.48 ms | 8.10 / 8.90 ms | 0.69 GiB | 1.67 GiB |
| Mirage `2880 × 1800` Retina | Ultra | 323.4 ms | 4.09 / 5.11 ms (6.89) | 3.86 / 4.27 ms | 8.26 / 9.00 ms | 0.69 GiB | 1.86 GiB |
| Inferno `2880 × 1800` Retina | Low | 435.5 ms | 5.82 / 8.48 ms (17.66) | 4.60 / 5.25 ms | 9.21 / 10.36 ms | 0.81 GiB | 2.83 GiB |
| Inferno `2880 × 1800` Retina | Medium | 479.7 ms | 5.93 / 8.88 ms (17.43) | 4.71 / 5.48 ms | 9.35 / 10.19 ms | 0.81 GiB | 3.34 GiB |
| Inferno `2880 × 1800` Retina | High | 475.1 ms | 6.13 / 9.11 ms (16.40) | 4.89 / 5.50 ms | 9.43 / 10.05 ms | 0.82 GiB | 3.60 GiB |
| Inferno `2880 × 1800` Retina | Ultra | 469.5 ms | 6.55 / 9.42 ms (17.65) | 5.31 / 6.21 ms | 9.98 / 11.01 ms | 0.81 GiB | 4.26 GiB |

Warm `.m3bin` progressive mip-2→0 load in `render3d` tests reached `109 ms` on `de_mirage.pack` (327 mip-0 upgrades streamed across 14 steps), and switching back to a cached map in the 3-entry VRAM LRU cache took **`0.28 ms`** (`280 µs`). Compared to earlier non-zero-copy builds, Inferno `2880 × 1800` Peak RSS dropped **61%** (`2.25 GiB` → `0.81–0.82 GiB`) while `playback_submit` dropped from `5.54 / 5.73 ms` to `4.89 / 5.31 ms` (High / Ultra).

**Current `deadeye-m3-v9.metallib` pass (GPU-driven ICB, 2-pass SPD Hi-Z, `RG11B10Float` bloom, `povfin` v2):**
- Dust II `3832 × 2400` Retina High Follow (`--benchmark`): `playback_submit` median **`4.78 ms`**, `seek_submit` median **`6.62 ms`** / p95 **`9.97 ms`**.
- Dust II live `BLOOD_UI_METAL_TRACE=1 --pace 60` Eyes: `n=119`, **`drops=0`**, `presented=115`, **`64.8` changed frames/sec**, `playback_interval` median **`16.67 ms`** / p95 **`16.80 ms`**.
- Real-pack `render3d` tests (`11/11`): `de_mirage.pack` cold prepare **`164 ms`**, warm `.m3bin` progressive **`143 ms`**.

### Collision-mesh fallback (`app/perspective.blood`)

The benchmark uses a 960 × 600 point headless Blood UI surface at 2× backing, rendering at 1920 × 1200 pixels. It samples twelve evenly spaced moments per scored round after freeze time, cycling Follow, First person and Free. It chooses the first living player with a valid pose. Durations include camera placement, scene construction, GPU completion and texture binding. They exclude import, frame lookup, UI composition and display refresh. These measurements cannot predict end-to-end display FPS.

The first render is separate. Warm percentiles use nearest rank. Initialization includes any shader work left to the driver in a fresh test process. Driver caches and system load can change these timings considerably.

Blood 0.0.19 release tests on an Apple M5 Max with 128 GiB, macOS 26.5.2 and AWPy 2000951. Each row represents a different local recording. The seven runs covered 1,781 warm frames.

| Map | Triangles | Warm frames | Initialization (ms) | First render (ms) | Warm p50 (ms) | Warm p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mirage | 73,290 | 215 | 19.16 | 8.92 | 1.05 | 1.64 |
| Dust II | 239,917 | 227 | 30.16 | 13.42 | 1.35 | 2.59 |
| Nuke | 89,563 | 419 | 26.66 | 14.26 | 1.27 | 2.76 |
| Inferno | 547,863 | 191 | 32.99 | 12.42 | 1.24 | 2.65 |
| Ancient | 455,880 | 251 | 28.75 | 14.85 | 1.26 | 2.64 |
| Cache | 338,375 | 203 | 224.21 | 12.89 | 1.34 | 3.41 |
| Anubis | 378,619 | 275 | 26.38 | 15.35 | 1.35 | 2.79 |

A separate memory check ran a minimal Blood UI window at 1920 × 1200 with the Mirage recording. Each process parsed the demo, loaded the mesh, rendered successive ticks and presented offscreen without pacing. Peak process footprints from `/usr/bin/time -l` were 482.0 MiB over 80 frames, 477.0 MiB over 720 frames and 484.4 MiB over 2,900 frames. This checks for growth as textures turn over. It includes parsing, the decoded match and rendering resources, and excludes the full desktop library.
