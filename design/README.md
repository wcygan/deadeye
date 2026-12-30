# Deadeye interface guide

Open [the interactive v2 prototype](v2/index.html) in a browser to inspect the complete Deadeye v2 design system (`00-system.html`), Match Library (`01-library.html`), Match Overview (`02-overview.html`), CS2LENS 2D Replay (`03-replay-2d.html`), JTs-Hud Fullscreen 3D Broadcast HUD (`04-replay-3d.html`), and Settings (`05-settings.html`).

The native macOS Blood UI implements these exact layout, token, and interaction conventions across all screens.

## Layout and interaction conventions

| Screen | Design & primary task |
| --- | --- |
| **Welcome** | First launch only. A centered greeting with one **Download CS2 maps** button. Once Valve's map photos arrive, they fill the window and change every 7 seconds. Over the lower part: heading and percent, the liquid-filled progress tube, a turning cog with stage, speed and time left, and seven photo tiles (dim, red outline while being built, green when ready). |
| **Match Library** | Single `48 px` topbar (`Import demo`, Shortcuts, standard Settings gear). Spacious `74 px` match rows with `44 px` map crests, bold team names, tabular score pill, size/date, and a trailing `…` Match Actions menu. Filter via search, custom 2-column visual Map Picker (Active Duty incl. Cache), and Sort. Inline import progress strip when importing. |
| **Match Overview** | Full-width map hero banner with high-contrast dark `FINAL` / half-split pill and a single primary `Open Replay →` CTA. Direct `01–24` horizontal round strip below the hero, followed by clean full-width CT & T scoreboards with native cached Steam profile avatars. |
| **2D Replay (CS2LENS)** | Seamless matte charcoal canvas (`#1B1D1F`) with hanging centered round clock pill, frameless monochrome architectural radar with directional CT-blue / T-amber teardrop pins & pill nametags, floating vertically-centered CT & T HP pills with weapon/equipment sub-rows, direct `01–24` round strip, and single-line media scrubber. |
| **3D View (JTs-Hud)** | Edge-to-edge fullscreen Metal 3 viewport with zero permanent sidebars or chrome bars. Floating JTs-Hud horizontal overlay: quiet top-left nav pill (`< Overview \| 2D \| 3D ⚙`), top-left frameless mini-radar, top-center split-color broadcast scoreboard + C4 pill, top-right `CT VS T` alive counter + edged killfeed, bottom-edge 10-player horizontal strip + centered focused player capsule with Steam avatars, and an auto-hiding floating playback dock (`H` or bottom-edge hover). |
| **Settings** | Grouped macOS Settings cards: the **CS2 maps** setup panel, which is the same panel that replaces 2D and 3D until a match's map is installed (seven map photos, the same cog and liquid-filled progress tube, speed and time left), **Playback & Rendering** switches and segmented controls, and **Local Folders & Storage**. |

## Visual rules

- Use neutral charcoal surfaces: chrome `#0B0C0E`, canvas `#101114`, surface `#16181D`, elevated `#1E2128`, hairline `#262932`, control border `#353944`, and neutral selected pills `#292D36`.
- Reserve **Deadeye Crimson `#E53E49`** strictly for the Deadeye mark, primary CTAs, timeline playhead, active toggles, and focus rings.
- Use primary ink `#F3F4F6`, secondary `#A8AFBC`, muted `#737B8A`, and tabular figures for scores, clocks, cash, and scoreboard columns.
- Pair CT blue (`#6CB6FF` / `#49A8E0` / `#1B9AE8`) with circles and T gold (`#F2C46D` / `#E59A2E` / `#E5A317`) with squares. Never infer a position from missing samples.
- Validate both `1440 × 900` and `1080 × 700` Retina captures with `ui.lint_layout`, including long player/team names and missing assets.
