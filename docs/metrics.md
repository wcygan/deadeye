# Reading a match

[Deadeye's match model](../app/match.blood) uses the [pinned Bloodhound statistics](https://github.com/wcygan/bloodhound/blob/7c81bba306a2623f00f946efa74e04d62940cc0c/lib/stats.blood) and [round and economy tables](https://github.com/wcygan/bloodhound/blob/7c81bba306a2623f00f946efa74e04d62940cc0c/lib/datasets.blood). Different analysts use different rules for assists, trades and damage. The figures here follow these definitions.

## Score and rounds

The first team starts as CT. Both teams keep their places and colors on the Overview page through side changes. A round's mark takes the color of the team that won it. In 2D replay the marks and players use the color of their side in that round. Each live round's roster votes against the known starting sides by stable player ID. A majority of returning players on the opposite side indicates a swap. This handles overtime without assuming that every block of three or twelve rounds starts with a swap. A substitute joins the team corresponding to their observed side in a confirmed round.

A recorded team name needs support from a majority of the roster. Otherwise Deadeye uses a player name as a local label or falls back to Team A and Team B. Identical display names do not merge accounts. Spectators and players without a usable nonzero account ID are omitted from the individual scoreboard.

- A round begins at its recorded start, goes live at freeze end and awards a point on the result tick. Review can continue through the aftermath. The next spawn belongs to the next round.
- A discarded buy following a technical restart is outside the playable interval. When the final result and official end coincide, playback continues to the last recorded player sample or gameplay event. This keeps a death visible even if the recording ends before the next position sample. Estimated utility expiration times do not extend the match.
- Warmup, rounds marked as knife rounds, freeze time and discarded intervals do not count toward player histories. The original recording and cache keep these events. Bloodhound tags rounds containing knife or bayonet kills and no other non-world kills, which can exclude a rare all-knife competitive round.
- A surrender during the final buy can award a point without a recorded freeze end or official end. The scoreboard uses the roster at the buy to confirm the winning team. The round remains partial and the clock shows a dash. Deaths after this result stay in the raw data and do not enter the live feed or player histories. The round still counts toward the non-knife round total.
- A partial result reports only confirmed points. Missing boundaries, a gap in round numbers, an unknown winner, tied or absent side evidence, missing snapshots and an invalid tick rate can all make a result partial. A standard first-to-13 result, a three-round-half overtime finish, a regulation or overtime tie, or a surrender can qualify as complete. Other rulesets may show as partial. The recording's tick rate drives timing, with a 64 Hz fallback for invalid rates.

## Player statistics

| Metric | Definition |
| --- | --- |
| K | A credited kill excludes suicides and kills of known teammates. An unknown side alone does not disqualify a recorded attacker. |
| D | A recorded death, including a suicide, a team kill or a world death. |
| A | Recorded assists plus qualifying flash assists inferred while the opponent was still blind. One player receives at most one assist per kill. More than one teammate can receive an assist. |
| K − D | Kills minus deaths. |
| ADR | Opponent health damage divided by counted rounds. Each hit is capped at the victim's remaining health. Armor damage, overkill, self-damage and known friendly fire do not count. Both sides must be known for damage credit. |
| HS % | Credited headshot kills divided by credited kills, multiplied by 100. Bloodhound returns zero with no kills. |
| KAST % | Percentage of counted rounds with a kill, assist, survival or traded death. A round qualifies at most once. |
| Traded death | Bloodhound looks for the killer's subsequent death at the hands of the victim's side within 5.25 seconds, rounded to demo ticks. A revenge kill can match only one earlier death. This is a timing rule. It does not establish line of sight or intent. |
| Opening kill or death | Bloodhound uses the first eligible death event in each round. A suicide has no opening kill credit. Friendly fire can count as an opening kill even though it earns no credit in K. |
| Utility damage | Opponent health damage from HE grenades, incendiaries and fire, subject to the same cap as ADR. |

Bloodhound uses the count of non-knife rounds in the recording for ADR and KAST. In demos with substitutions or disconnects this can differ from the number of rounds a player was connected. Missing death evidence counts as survival in KAST. Where the parser produces no player statistics, the scoreboard leaves metrics unavailable.

## Equipment

The economy table compares all rounds. It has no button yet and opens with `--dialog economy`. Team columns stay fixed when the sides switch. Bars extend from the center on a common dollar scale. A dash means the recording lacks a value. If Deadeye cannot confirm the teams, the row shows the two sides without assigning them to teams.

Team equipment is the combined value of the sampled loadouts at freeze end. An asterisk beside a round means Bloodhound used the start or result tick because the freeze end was missing. The figure includes retained weapons. It does not measure cash spent.

The first observed buy and the first detected change of sides are labeled pistol. Other buys are eco below $5,000, force from $5,000 through $19,999 and full from $20,000. Missing equipment stays unknown.

Scroll or use the up and down arrows to page through rounds. Home and End go to the first and last pages. Click a row or press Tab and Return to open the round in replay.

## Map studies

[Map studies](../app/study.blood) keep the original round and tick for each example. Side filters follow the side recorded at that moment, including after swaps. On a multilevel map, a point below the floor split belongs to the lower floor. A point exactly at the split belongs to the upper floor. Missing or invalid coordinates are omitted.

**Movement.** A trail looks back from the current tick, at most to freeze end. It uses recorded positions of a living player. The line breaks across a missing frame, a gap over four ticks, death, a change of side or floor, or a jump over 128 world units between samples. A path after a respawn starts again. The connecting lines show the order of observations. They cannot establish an exact route between samples.

**Openings.** Compare the same map and side using elapsed time from each round's freeze end. Each recording uses its own tick rate. Paths stop at the requested duration or the round result, whichever comes first. Matching map names alone cannot establish that two recordings used the same map revision.

**Deaths and kills.** A heatmap cell counts events in a 128 × 128 world-unit square on the active floor. A death uses the victim's recorded position, including deaths to teammates or the world. A kill uses the credited attacker's position. The cell center is a drawing aid. Each example keeps the original coordinates. These counts include the playable aftermath and do not measure time spent in a location or the likelihood of dying there.

**Smoke placements.** A placement uses the recorded bloom position and time. For each side, Deadeye visits blooms in time order. A bloom with unknown side stays separate. Two examples in a group must be at most 128 world units apart horizontally and 64 units apart vertically. If several groups qualify, the group with the smallest maximum horizontal distance wins. The marker uses the first example. Groups rank by the number of distinct rounds, then the number of blooms. Multiple throws in one round count as a single round.

Release time is the first recorded smoke projectile tick. It requires a unique projectile with the same entity number and serial in the same live round. Its lifetime must include the bloom and its known thrower and side must agree. An unmatched bloom still has a location and time, but the release stays unknown. Placement alone cannot establish how much vision a smoke blocked or what a player perceived.

## Check a recording

Run the synthetic cases with `blood test app/match_tests.blood` and `blood test app/study_tests.blood`. To check a complete local match against a known result, set the demo path and score together. Enter the starting CT team first. The example expects the first team to lose 10–13.

```sh
BLOOD_NO_VERDICT_CACHE=1 \
DEADEYE_TEST_DEMO="$HOME/Downloads/match.dem" \
DEADEYE_TEST_SCORE="10-13" \
blood test --release app/match_tests.blood --timeout 60
```

The opt-in test imports into a temporary directory, reopens the versioned cache, checks every round boundary and reconciles each player's kill and death history with the scoreboard. The original recording stays read-only. The cache bypass ensures a previous successful test cannot stand in for the selected file.
