# Deadeye user stories

These stories describe the review workflows in the [product spec](SPEC.md). See [Testing](TESTING.md) for reproducible checks. Each acceptance check describes something a player or tester can observe.

## Milestone 1 · Review one match

| ID | User story | Acceptance check |
| --- | --- | --- |
| 01 | As a player, I want to drop in a demo so I can review it with CS2 closed. | Open the same local file by picker and by drop while offline. Both show the same map, score and rounds. |
| 02 | As a player, I want to find my fights without watching an entire match. | Select a scoreboard row and filter by kills or deaths. The list includes both halves and preserves the selected player through side changes. |
| 03 | As a player, I want to watch the buildup to a death so I can review my approach. | Select a death. Playback pauses five seconds earlier, clamped to the round start. The exact event stays marked. |
| 04 | As an entry player, I want to see the gap to the teammate behind me. | Pause, slow down and step between samples. Both players remain identifiable. Missing positions are marked unknown. |
| 05 | As a reviewer, I want to replay the same exchange from either team's perspective. | Switch the highlighted player without moving the clock. Seek away and back. The same players are alive at the same positions. |
| 06 | As a keyboard user, I want to review a round without relying on tiny targets or team colors. | Reach controls by Tab, see focus, play and seek by keyboard, and distinguish teams in grayscale. |
| 07 | As a player, I want a useful explanation when a recording or map cannot be opened. | A broken demo leaves the last review intact. A missing radar still allows scoreboard and event review. |

## Milestone 2 · Keep a library

| ID | User story | Acceptance check |
| --- | --- | --- |
| 08 | As a returning player, I want to find last week's match by map, date or teammate. | Filters work offline after restart. Importing a renamed copy yields one match. |
| 09 | As a coach, I want to save a short note at a decision point so we can discuss it later. | Reopen the note after restart. The same match, player, round and tick appear, paused. |
| 10 | As a player, I want to manage disk space without losing recordings or notes. | Clearing derived data preserves originals and notes. Rebuilding restores the review. A missing original offers a way to locate it. |

## Milestones 3 and 4 · Tactical analysis and 3D

| ID | User story | Acceptance check |
| --- | --- | --- |
| 11 | As a caller, I want to compare our opening routes on the same map and side. | Choose rounds and align them at freeze end. Each path links to its original replay. |
| 12 | As a support player, I want to find repeated smoke landings and study their timing. | Select a cluster to see the thrower, round and release time for each example. Open the lead-up to any throw. |
| 13 | As a coach, I want to inspect potential sightlines before discussing a missed trade. | A paused overlay identifies its geometry and limitations. If required data is absent, the result is unknown. |
| 14 | As a player, I want to inspect an angle from a reconstructed first-person view. | Enter 3D from a selected player and return to the map without changing the tick. The view is labeled as a reconstruction. |
| 15 | As a reviewer, I want to follow a folder import while watching a different match. | Keep playing in 2D during import. Cancel the remaining queue, check the counts, and retry one canceled recording. Completed matches survive a restart. |
| 16 | As a coach, I want to see the evidence for a trade opportunity. | Compare the one-tick-before support geometry with the recorded kill chain. A smoke, flash, different floor or missing position has a visible effect on the evidence. |
| 17 | As a player, I want to find repeated engagements and compare the approaches. | Filter victim or attacker locations by side and focus. Select a group, jump to its event and return to the lead-in. |
| 18 | As a reviewer, I want to understand areas of influence. | Compare vision and travel estimates at the same tick. Inspect the included origins and unavailable inputs. |
| 19 | As a coach, I want to inspect cover from several angles. | Switch Follow, Eyes and Free without changing the playhead. Fly the camera with playback paused. Return to 2D when geometry is unavailable. |
