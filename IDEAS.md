# Deadeye feature ideas

**Parked for later · 30 December 2026**

The current priority is reliable, responsive offline review. These 36 ideas are research notes. Their order carries no implementation commitment.

The links show related work. The first group covers tasks other products already support, though the details vary. The remaining groups link to the closest examples we found. The local tests used professional recordings and did not measure whether players improved.

## 21 ideas with established competitors

### Review one match

- **R01** Step through deaths with a five-second lead-in. The basic jump already works in Deadeye. [Grindhouse](https://grindhouse.gg/docs/replays/)
- **R02** Find deaths while reloading or holding a grenade. [SCOPE.GG](https://scope.gg/guides/cs2-stats-match-analysis/)
- **R04** Inspect a teammate’s angle at the same moment. [Grindhouse](https://grindhouse.gg/docs/replays/)
- **R05** Save one adjustment and revisit it at the exact moment. Existing bookmarks already cover part of this. [SCL](https://help.scl.gg/article/33-2d-demo-viewer-documentation)
- **R20** See whom a flash blinded and who followed up. [CStonx](https://cstonx.com/en/guide/replay)
- **R25** Find rounds where the team lost a numerical advantage. [WatchDemo](https://watchdemo.pro/en/help)

### Search recordings

- **R06** Find events across the library. [CStonx](https://cstonx.com/en/guide/replay-analyse)
- **R07** Filter for the exact five players and check recording coverage. [Grindhouse](https://grindhouse.gg/docs/scouting/)
- **R08** Match both teams’ equipment at the start of the round. [CS2.CAM](https://cs2.cam/en/wiki/playbook)
- **R10** Trace a grenade from its landing back to the throw. [SCL](https://help.scl.gg/article/33-2d-demo-viewer-documentation)
- **R11** Check whether teammates entered an area after a smoke bloomed. [SCL](https://help.scl.gg/article/33-2d-demo-viewer-documentation)
- **R12** Rerun a saved question while keeping the original examples. [Memorin](https://memorin.app/playground)
- **R17** Draw a formation and find rounds that match. [CStrike](https://cstrike.gg/wiki/cenarios)
- **R18** Search for movements and events in a specified order. [Memorin](https://memorin.app/playground)

### Study other players and teams

- **R13** Align two rounds at the same event and overlay movement. [CStonx](https://cstonx.com/en/guide/replay-analyse)
- **R14** Scout an opponent or check what your own team gives away. [CS2 Demo Lab](https://cs2demolab.com/scout-faceit-opponent)
- **R15** Find a professional defender who plays your position. [GameSense](https://gamesense.tv/guides/cs2-pro-demos)
- **R19** Group recurring openings into a playbook. [CS2 Demo Lab](https://cs2demolab.com/cs2-playbook)
- **R21** Compare teammate partnerships when both players were alive to help. [CStonx](https://cstonx.com/en/guide/replay-analyse)

### Practice

- **R23** Rehearse a chosen two-player grenade sequence. [Grindhouse](https://grindhouse.gg/docs/modes/strats/)
- **R24** Choose a move before the replay reveals what happened. [FragLedger](https://fragledger.com/pro)

## 4 ideas with a distinctive use

We found related tools but no public documentation of these exact workflows.

- **R03** Find the teammate who damaged your killer even when no trade was credited. [Grindhouse missed trades](https://grindhouse.gg/docs/matches/)
- **R22** Measure whether a runner crossed a line before a smoke bloomed elsewhere. [ReplayDojo manual review](https://www.replaydojo.com/en/cs2/guides/analyze-cs2-utility)
- **R35** Recover plant attempts that never finished, even when the recording lacks start events. [Awpy event requirements](https://awpy.readthedocs.io/en/latest/datasets.html)
- **R36** Start from your own action and find a player who repeats it against different opponents. Opening smokes had the strongest evidence. [GameSense player roles](https://gamesense.tv/tools/pro-positions)

## 9 ideas that need more evidence or inputs

- **R09** Compare similar fights with different teammate responses. Strict matches were rare. [SCL](https://help.scl.gg/article/33-2d-demo-viewer-documentation)
- **R16** Compare opening fights by position and equipment. Rankings were unstable. [HLTV interview](https://www.hltv.org/news/40128/why-were-still-waiting-for-counter-strikes-data-revolution)
- **R26** Separate carried equipment, drops and new spending. Transfers need reconciliation. [StateTrak](https://github.com/Jaeder42/state-trak-local)
- **R27** Review stopping before the first shot. Earlier movement samples can mislead. [CSReview](https://csreview.app/cs2-aim-review)
- **R28** Test trade angles and flash exposure. A clear line alone cannot establish reaction time. [Grindhouse](https://grindhouse.gg/docs/matches/mistakes/)
- **R29** Estimate what a defender could cover. Spotting and route evidence can be incomplete. [CSReview](https://csreview.app/cs2-map-control-fog-of-war)
- **R32** Simulate an alternate throw or route. Validate collision and smoke behavior first. [CStonx](https://cstonx.com/en/guide/nade-solver)
- **R33** Prepare picks and bans. Requires ordered veto records. [Skybox](https://skybox.gg/edge/)
- **R34** Hear team calls alongside replay. Requires permitted, synchronized audio. [CS2.CAM](https://cs2.cam/en/wiki/voice-comms-sync)

## 2 ideas that failed their local tests

- **R30** Predict a plant site from opening clues. Adding the first smoke worsened the forecast on every tested map. [Grindhouse scouting](https://grindhouse.gg/docs/scouting/)
- **R31** Assign a win-probability cost to a decision. The estimates missed calibration, and a change in odds cannot establish what another choice would have caused. [Leetify win probability](https://leetify.com/blog/leetify-rating-update/)
