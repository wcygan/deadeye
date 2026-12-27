---
name: deadeye-dev-loop
description: >-
  Run Deadeye's fast Blood dev loop with automatic session restore, live
  inspection/steering via scripts/ctl.sh, live Retina screenshots, and
  measured edit-to-frame feedback-loop telemetry. Use when iterating on
  Deadeye UI, 2D/3D HUD, cameras, or playback instead of slow full .app
  repackaging.
---

# Deadeye Dev Loop (Fast Build + Auto-Restore + Live Control)

Blood compiles AOT rather than hot-swapping code in memory. Deadeye bridges
that gap with three zero-dependency mechanisms so iterating on UI/3D feels
instant and never loses your place:

1. **Automatic Session Restore (`$DEADEYE_HOME/session.json`)**:
   - Written atomically by `app/session.blood` on page/round/player/camera
     changes (throttled to `250 ms` while playing) and always flushed on quit.
   - Restores exact `page`, `match`, `round`, `tick`, `player` (by SteamID),
     `camera` (`eyes | follow | free` + free-cam coordinates), `running`,
     `xray`, `world_dock_shown`, and window dimensions whenever launched
     without explicit `--page` / `--match` / `--capture` overrides.
   - Pass `--no-restore` to force a clean start at the Match Library.
2. **Offline-Safe Live Control Bridge (`--dev` / `DEADEYE_DEV=1` + `scripts/ctl.sh`)**:
   - Polls `$DEADEYE_HOME/dev/cmd.json` every `16 ms` (zero network sockets,
     works under `sandbox-exec (deny network*)`) and writes structured
     `DevAck` JSON with `elapsed_us` and fresh `SessionState` to `ack.json`.
3. **Fast Incremental Relauncher (`scripts/dev.sh`)**:
   - Builds with `blood build --dev -o ./deadeye`, gracefully asks the running
     instance to save `session.json` and exit, and relaunches it right back on
     the exact tick and camera while printing `build`, `stop`, `launch`, and
     `total` millisecond timings.

## Choosing the Right Loop

| Goal | Command | Typical Latency |
| --- | --- | --- |
| Logic / layout unit tests | `blood test app/<module>_tests.blood` | `0.5–2 s` |
| Edit → see live macOS window at exact same spot | `scripts/dev.sh` | `1.5–4 s` |
| Continuous watch-and-restart on save | `scripts/dev.sh --watch` | `1.5–4 s` per save |
| Live inspect / steer / screenshot running window | `scripts/ctl.sh <cmd>` | `15–40 ms` |
| Full release `.app` for Spotlight / distribution check | `scripts/package.sh --maps dist/Deadeye.app/Contents/Resources/maps` | `10–20 s` |

Use `scripts/dev.sh` during active iteration. Only run `scripts/package.sh`
when you want to refresh the ad-hoc signed `dist/Deadeye.app` bundle for
Spotlight.

## Inspecting & Steering the Live Window (`scripts/ctl.sh`)

When Deadeye is running via `scripts/dev.sh` (or `./deadeye --dev`):

```bash
# Read exact live state (falls back to session.json if Deadeye is closed)
scripts/ctl.sh state

# Jump screens live without restarting
scripts/ctl.sh go overview
scripts/ctl.sh go radar
scripts/ctl.sh go world
scripts/ctl.sh go settings

# Seek to an exact round, tick, player slot, or camera mode live
scripts/ctl.sh seek --round 3 --tick 17065 --slot 2 --camera eyes
scripts/ctl.sh pause
scripts/ctl.sh play
scripts/ctl.sh dock on
scripts/ctl.sh xray on

# Capture the exact live window as a Retina PNG for visual review
scripts/ctl.sh screenshot /private/var/folders/p7/kfyyv1w52ysfph38t18dqgd00000gn/T/opencode/live.png

# Save session.json and quit cleanly
scripts/ctl.sh quit
```

> **Agent workflow tip:** Before guessing what the user is looking at, run
> `scripts/ctl.sh state` (or read `$DEADEYE_HOME/session.json`) and
> `scripts/ctl.sh screenshot ...`, then inspect the screenshot directly with
> `read`. After editing `.blood` files, run `scripts/dev.sh` so the user's
> window reopens at the exact same match, round, tick, and camera.

## Measuring Feedback-Loop Speed

Every `scripts/dev.sh` run prints phase timings:

```text
dev-loop: build=<ms>  stop=<ms>  launch=<ms>  total=<ms>  pid=<pid>
```

Every `scripts/ctl.sh` run prints round-trip latency on stderr (`ctl_rtt_ms=<ms>`)
plus in-app handler time inside the JSON (`elapsed_us`).

### Target Budgets (Apple Silicon)
- **Warm incremental `--dev` build (`build_ms`)**: `< 2,500 ms` (consider
  `BLOOD_DAEMON=1` if repeated check/build overhead grows).
- **Graceful stop + session flush (`stop_ms`)**: `< 250 ms`.
- **Window open + dev channel ready (`launch_ms`)**: `< 1,200 ms` (Library)
  or `< 2,500 ms` (restoring a cached match straight into 2D/3D).
- **Live control command RTT (`ctl_rtt_ms`)**: `< 50 ms` (`elapsed_us < 2,000 µs`
  for non-screenshot commands).

If `build_ms` spikes significantly on a single-file UI edit, check whether an
edit touched a widely-imported shared header (`app/state.blood`,
`app/theme.blood`) vs. a leaf screen (`app/overview.blood`, `app/stage.blood`).

## Rules & Safety

- **Isolate automated tests:** Always set a temporary `DEADEYE_HOME` when
  testing `scripts/dev.sh` or `scripts/ctl.sh` in CI/automated checks so the
  user's personal library and `session.json` are never disturbed.
- **Keep offscreen CLI deterministic:** `--capture`, `--benchmark`, and
  `--import` automatically bypass `session.json` restore and never start the
  dev command bridge.
- **No screenshots in Git:** Save live captures under
  `/private/var/folders/p7/kfyyv1w52ysfph38t18dqgd00000gn/T/opencode/` (never
  inside the repository).
- **Final finish gate:** Before declaring a milestone done, still run
  `blood check`, `blood lint`, `BLOOD_NO_VERDICT_CACHE=1 blood test --release`,
  and `scripts/verify-offline.sh`.
