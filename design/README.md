# Deadeye interface guide

Open [the interactive study](review.html) in a browser. Select **Sable → Review death**. Use the three time buttons or the arrow keys to compare the approach, contact and death. Select another player to locate them without moving the clock. Escape returns to the overview.

The study uses fictional match data and three hand-placed snapshots of round eight. The round strip gives context only. Continuous playback, seeking and file import belong to the [native app](../docs/guide.md). It makes no network requests and includes no map assets. Without radar artwork, the scoreboards and event controls still work.

## Layout and interaction conventions

The native app implements these layout and interaction conventions in Blood UI.

| Player question | Screen and action |
| --- | --- |
| Which match was it? | Library rows pair a small badge with the map name, date, teams and score. Search and map filters stay in place on return. Open the row for Overview or use Replay to bypass it. |
| Where did I struggle? | Overview places the final score over a darkened scene. Align both rosters by statistic. Selecting a player reveals their events in place. Give the selected event one prominent action. |
| How far behind was the next player? | Replay centers the clock between the live scores. Keep players on either side of the radar. Fit both floors to the available space with equal horizontal and vertical scale. Select a roster row to highlight the matching numbered marker. Keep the original death as the reference when focus changes. |
| What happened next? | Put round outcomes above the transport. In the app, distinguish the playhead, selected event and lead-up interval. Keep current round, clock and score synchronized. Back restores the originating view. |

## Visual rules

- Use graphite for the shell `#101114`, canvas `#151619` and grouped surfaces `#1C1E22`. Divide rows with `#30333A`. Reserve raised `#26292F` surfaces for controls.
- Use primary text `#F4F4F5` and secondary text `#C4C7CE`. Use the system sans at 14 px, short 11–12 px captions and tabular figures. Give scores and timers 26–32 px. Align numeric columns to the right.
- Keep crimson in the Deadeye mark. Use apricot `#FF824C` with dark text for the main action, outline keyboard focus, and underline active tabs. Keep the selected row visible when focus moves.
- Pair CT blue `#7BC4FF` with circles and T gold `#FFD17A` with squares. Repeat the roster number on the map. An elimination changes both the marker and the roster label. Never infer a position from missing samples.
- Start at 1440 × 900. At 1080 × 700 keep score, ten players, map and transport visible. Move secondary tools into a drawer before shrinking names. Truncate names visually only and keep full names available to assistive technology.
- Preserve map aspect ratio and floor. Missing artwork must leave the title and next action available. If the radar is unavailable, hide the markers and explain why.
