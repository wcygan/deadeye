# Deadeye product specification

**Local macOS build 0.1.0** · [User stories and acceptance criteria](STORIES.md) · [User guide](docs/guide.md)

Deadeye is an offline desktop app for reviewing Counter-Strike 2 demos. Its first job is to help a player answer a specific question after a match. *When I died entering the site, where was the next player and what happened in the five seconds before contact?*

A player should be able to answer that question without launching CS2. A coach should be able to bookmark the moment, revisit it with the team and compare it with another round.

## First review

A player drops a local demo into Deadeye and selects their name on the scoreboard. They choose **Deaths** and select the first death in round eight. The replay opens paused five seconds before the death, with the player highlighted and the death marked on the timeline. They press Space, watch the gap to the second player grow, and replay the lead-up. They can see the spacing. Whether a teammate could have made the trade remains a coaching judgment.

## Review workflows

| Milestone | User outcome | Exit test |
| --- | --- | --- |
| 1 · Review one match | Open a local demo, find a fight and watch it from above. | A first-time user can complete the review above offline, then return to the same tick after seeking away. |
| 2 · Keep a library | Search past matches, resume a review and save notes. | Restart offline and reopen a bookmark at its original match, round, tick and selected player. |
| 3 · Study patterns | Compare openings, utility and sightlines across rounds. | Each comparison links to its source rounds. Show available map provenance, game build differences, sample size and assumptions. |
| 4 · Inspect a viewpoint | Switch from the map to a reconstructed 3D player view. | Switching views preserves player, tick and playback state. Missing assets leave 2D available. |

The macOS build includes all four workflows. The native Blood interface uses Metal for display and 3D rendering. Both views use the same replay clock. Windows requires a separate host and verification.

## Interface direction

Follow the [Deadeye UI guide](design/README.md) and [clickable review study](design/review.html). The library uses compact rows. The overview pairs both scoreboards with a map scene and final score. Replay gives the radar the remaining space between the live rosters, with the clock above and round history and transport below.

Keep Deadeye’s crimson logo distinct from the apricot action and selection color. Show the player’s chosen event and the five-second lead-up as separate points on the timeline. Preserve the event when the player inspects a teammate.

## Interaction

- **Open.** Offer a file picker and drag-and-drop for uncompressed `.dem` files and folders. Show per-file progress, errors, cancellation and retry. Importing the same bytes updates the location and preserves bookmarks. Keep the previous match usable if opening fails. Explain whether the file is unreadable, incomplete or unsupported when the parser can distinguish those cases.
- **Overview.** Show the map, score, teams, round winners and a scoreboard with kills, deaths, assists, ADR, KAST and the [other defined metrics](docs/metrics.md). Show equipment by team at each freeze end. Keep a player's identity across side swaps. Mark partial match data explicitly and mark unavailable figures with a dash.
- **Replay.** Keep a round strip, player list, radar, event list and one timeline visible together. Show facing, team, health and deaths. Distinguish teams by shape as well as color. Highlight the selected player across views. Show which floor is active on multilevel maps.
- **Navigate.** Space toggles playback. Left and right seek five seconds. Offer single-sample stepping and 0.25×, 0.5×, 1×, 2× and 4× speeds. Selecting an event pauses at the later of round start or five seconds before the event. A separate action jumps directly to the event tick. Back restores the previous filters and selection.
- **Return.** The library remembers the last reviewed moment. A bookmark adds a short note at the current tick. Removing a library entry never deletes the source demo. Ask before discarding notes.
- **Analyze.** Offer movement trails, opening routes, utility, engagement locations and comparison rounds on the same map. Describe the samples and link back to them. Separate measured distance, estimated travel, geometry and recorded trades.
- **Change camera.** Provide Follow, Eyes and Free views using the available collision mesh. A missing player position, dead first-person subject or unavailable geometry should identify what is missing and how to continue.

## Data and trust

The pinned GitHub library supplies CS2 parsing, statistics, caching and spatial queries. The worker runs in a child process with its own task pool. The main process owns the SQLite library, replay model and presentation. See [architecture](ARCHITECTURE.md).

Use demo ticks as the shared clock. Read the tick rate from the recording. Sample positions every four ticks, or 16 samples per second at 64 Hz. Keep events at their recorded ticks. For a paused tick, use the latest valid sample at or before it in the round and apply intervening death events. Never interpolate through death, missing data or a round boundary. When a desired position is missing, show it as unknown.

Require calibrated radar art and a floor mapping for split levels. Validate them against available positions. If assets are missing or mismatched, keep the overview and event list available and explain why the map is unavailable. Never place players on a guessed map.

Keep demos, indexes and notes local. Identify a match by file contents so renaming or copying the file does not duplicate it. Version derived data by parser revision, sampling settings and schema. Rebuild stale data without losing notes. Keep user-provided originals read-only. The review flow requires no account, telemetry, cloud service or live game access.

## Evaluation

1. On a complete demo, compare round, kill and scoreboard values with the pinned parser. Check the first and last rounds, a side swap and an event between position samples.
2. Seek to the same event by timeline, event list and replay. Compare the selected player, tick, alive states and map coordinates. Test a death less than five seconds into a round.
3. Disable networking and repeat with a missing radar, a truncated demo and a duplicate file. Verify that prior reviews survive each failure.
4. Measure file selection to first usable replay, warm reopen and seek latency separately. Record hardware, demo size and sample interval. Aim for a paused seek to redraw within 100 ms at the 95th percentile over 100 seeks on the reference machine. Target 60 FPS during playback and report actual changed-frame submission intervals, including during imports. See [measurements](docs/performance.md).
5. Ask five players unfamiliar with Deadeye to find their first death and replay its lead-up without help. The proposed usability target is four successes within one minute of the overview appearing.

## Scope limits

The app excludes automatic downloads, live overlays, cloud sharing and automated coaching verdicts. The [spatial tools](docs/spatial.md) and [reconstructed cameras](docs/perspective.md) explain which geometry, smoke and player-state inputs they use. A geometric line of sight alone cannot establish what a player saw or knew.
