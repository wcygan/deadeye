# Deadeye user stories

Deadeye has one main path: import a demo, find a fight, watch it in 2D or 3D and save the moment. The eight stories below cover that path. Each check describes something a player or tester can observe. See [Testing](TESTING.md) for reproducible checks and the [product spec](SPEC.md) for the wider goals.

## The main path

| Step | User story | Acceptance check |
| --- | --- | --- |
| 1 · Set up | As a new user, I want to get replay working without Steam or an account. | The first launch opens a Welcome page. Start the map download with one click, and see the maps while waiting. Pause it, quit, reopen and resume without losing finished data. A lost connection or full disk is explained and can be retried. Import a demo and read its overview while the download runs. |
| 2 · Import | As a player, I want to add my demos without moving or changing the files. | Import by picker, by drop and by folder while offline. A renamed copy yields one match. A single demo opens its overview. Cancel a folder import and the finished matches remain. A canceled or failed file can be imported again. |
| 3 · Find a match | As a returning player, I want to find last week's match. | After an offline restart, search by map, team, player, file name or file date. Filter by map and change the sort order. |
| 4 · Read the overview | As a player, I want to see how the match went and find my fights. | See the score, rounds and both teams' statistics. Select a player and list their deaths or kills. The list covers both halves, and the player stays the same through side changes. |
| 5 · Watch the fight | As a player, I want to watch the buildup to a death so I can review my approach. | Select a death. Replay pauses up to five seconds earlier, never before the round starts. Play, slow down, step between samples, return to the lead-in and jump to the exact event. Every player stays identifiable, and missing positions are marked unknown. |
| 6 · Change the view | As a reviewer, I want to see the same moment from another player or angle. | Change player and switch between 2D and 3D without moving the clock. Use the Follow, Eyes and Free cameras, and move the free camera while paused. Seek away and back: the same players are alive in the same positions. |
| 7 · Save the moment | As a coach, I want to save a note at a decision point so we can discuss it later. | Save a bookmark from 2D and 3D. After a restart, it opens paused in 2D at the same match, player, round and tick. |
| 8 · Tidy up | As a player, I want to free disk space or fix a moved file without losing my recordings or notes. | Clear a match's replay data and rebuild it. The demo and notes remain. Locate a demo that has moved. Removing a match asks first and never deletes the demo. |

## On every step

| User story | Acceptance check |
| --- | --- |
| As a keyboard user, I want to review a match without relying on tiny targets or team colors. | Reach controls by Tab, see which one has focus, play and seek by keyboard, and tell the teams apart in grayscale. |
| As a player, I want a useful explanation when something cannot be opened. | A broken demo leaves the open match intact. A match without an installed map still has its overview. |

## Later

These stories are not part of the current app. Some of the code exists, but no button or shortcut opens it. They stay here for planning.

| User story | Acceptance check |
| --- | --- |
| As a caller, I want to compare our opening routes on the same map and side. | Choose rounds and align them at the end of freeze time. Each path links to its original replay. |
| As a support player, I want to find repeated smoke landings and study their timing. | Select a group to see the thrower, round and release time of each example. Open the lead-up to any throw. |
| As a coach, I want to inspect possible sightlines before discussing a missed trade. | A paused overlay names the map geometry it uses and its limits. If required data is absent, the result is unknown. |
| As a coach, I want to see the evidence for a trade opportunity. | Compare the positions one tick before the death with the recorded kills. A smoke, flash, different floor or missing position visibly affects the evidence. |
| As a player, I want to find repeated engagements and compare the approaches. | Filter victim or attacker locations by side and player. Select a group, jump to an event and return to its lead-in. |
| As a reviewer, I want to understand each team's area of influence. | Compare vision and travel estimates at the same tick. See which players were included and which data was missing. |
| As a player, I want to see each round's economy. | Compare both teams' equipment by round, and open the replay for any round. |
