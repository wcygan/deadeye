# Spatial evidence in Deadeye

A clear line between two players means the supplied static mesh did not block that line. A player might have been looking elsewhere, blinded, behind smoke or unable to react. Use the replay to examine the decision. Geometry alone cannot establish what a player perceived.

## Local map files

By default Deadeye looks under `~/.awpy/<patch>/` and uses one release per map. It prefers a radar with calibration data, then more spatial layers, then the highest numeric patch. Explicit radar and spatial roots override discovery independently. No files are fetched, copied into the repository or edited. Use trusted local assets that match the recording.

| Local file within one root | Used for |
| --- | --- |
| `map_data.json`, `radars/de_mirage.png` | A calibrated radar. Maps with vertical sections can also have a `_lower.png` file. |
| `navs/de_mirage.nav` or `de_mirage.nav` | Walkable areas, graph routes and reachability |
| `geometry/de_mirage.mesh` or `de_mirage.mesh` | Static sightlines and the 3D collision model |
| `de_mirage/collision.tri.zst` or `de_mirage/collision.tri` | Alternative MBTR v1 geometry. The loader keeps surfaces with the vision flag. |

Replace `de_mirage` with the exact map key. The source label identifies the local data. It cannot establish the version played on the server. A map update can make doors, walls and routes differ. The loader accepts navigation files up to 8 MiB and geometry up to 32 MiB, including the decompressed MBTR size. It handles missing or unreadable layers separately. Without geometry, static sightlines and vision control are unknown. Navigation can still support routes and reachability. Without navigation, the static mesh can still answer sightline queries.

### Detecting mismatched files

On opening a replay, Deadeye samples up to 512 rows across the recording. It checks living players with positions on a playing side. Navigation must contain the player's position on the same level. Geometry must have a walkable floor within eight vertical units of the player's feet. If fewer than a third of at least 64 usable samples fit a layer, Deadeye disables that layer and reports the counts. This check tolerates occasional jumps, props and gaps in the navigation surface. Short clips may lack enough evidence to run the check. A similar layout can pass it even when individual routes or walls differ.

For another recording with the same map key, `Assets.aligned` applies the same test without changing or reloading the open map. It rejects reuse if either loaded layer fails. Missing layers and too few samples leave the result inconclusive and allow reuse of the available data.

In a local check with one recording each from Ancient, Anubis, Cache, Dust II, Inferno, Mirage and Nuke, 83–89% of usable positions matched the named navigation mesh and 75–94% matched the floor. Both local geometry formats gave the same floor counts. Testing the same samples against other layouts from 22 AWPy maps gave at most 25% for navigation and 17% for floors. Ancient and Ancient Night share a layout and could not be distinguished this way. As a separate check, loading Nuke's files under Mirage's name disabled navigation at 8 of 420 positions and geometry at 12 of 420. Swapping just one file left the other layer available.

## Reading the overlays

The [spatial model](../app/spatial.blood) accepts living players with a recorded position and a playing side. It uses the [replay frame](../app/playback.blood) at the selected tick, including intervening deaths, damage, flash events and active utility. Coordinates and distances use Source world units.

| Evidence | Calculation and limits |
| --- | --- |
| Sightline | Bloodhound tests the straight segment between eye points, 64 units above the feet when standing and 46 when crouching. The distance is three-dimensional. Missing geometry or coincident endpoints give an unknown result. |
| Field of view | A 90° horizontal cone follows yaw. The fan samples 49 rays at eye height and stops each at a wall, smoke or the display range. No fan is drawn for a blind player or missing geometry or facing. Pitch, scoped zoom, temporary holes in smoke and partial exposure are outside this model. |
| Smoke | A sphere of radius 144 centered 52 units above the recorded origin approximates an active cloud. Smoke intersection and a clear geometric line can both be true. An airborne smoke grenade contributes no cloud. |
| Vision control | Bloodhound tests navigation area centers 46 units above ground against the eligible players' eye positions, yaw, static geometry and smoke. A player marked blind contributes no vision. A visible center does not imply visibility across the whole polygon. |
| Reachability | Bloodhound compares each side's shortest graph distance. A difference of at most 200 units counts as contested. An area whose center lies within 120 units of an active fire is treated as blocked. Fire spread and player movement choices remain uncertain. |
| Route | Bloodhound selects a minimum-travel-time path through directed navigation links. Times estimate travel between area centers. The line connects endpoints through intermediate centers. Within one polygon, the estimate uses straight-line distance at 250 units per second. The route ignores smoke, fire, reaction time and the held weapon. It is a static alternative to compare with the recorded movement. |

Control fractions weight each polygon by its horizontal area across the whole navigation mesh, including separate floors. Overlapping CT and T influence counts as contested. A position must lie inside a navigation polygon and within 72 units of its vertical bounds to start a route or contribute to reachability. This avoids projecting a player onto a distant floor. Jumping, standing on props or being near a boundary can exclude a player. The usable source count also excludes origins inside fire-blocked areas. No usable source means no estimate.

## Reproduce the checks

The [regression tests](../app/spatial_tests.blood) use synthetic walls, smoke, directed links, overlapping floors, malformed files and an in-memory filesystem. The real-demo benchmark imports through the same worker and binary cache in a temporary directory. It needs a complete local demo plus geometry and navigation for that map. With no demo specified it exercises a synthetic corridor. With a demo but incomplete map files, the test verifies the missing-layer behavior and skips timing.

```sh
blood test -k spatial
BLOOD_NO_VERDICT_CACHE=1 DEADEYE_TEST_DEMO="/path/to/match.dem" \
  blood test --engine native --release --timeout 90 --show-output -k 'spatial benchmark'
```

Set `DEADEYE_SPATIAL_ROOT` for that command to use a specific patch directory. The benchmark times the spatial functions with a monotonic clock. The sample includes up to twelve evenly spaced moments per scored round from freeze end to just before the result. It uses moments with at least two positioned living players. Sight and route use the first pair. The fan uses the first player and a 1,536-unit range. The timing excludes parsing, scene construction, drawing and presentation. Percentiles use the nearest rank.

## Check the geometry against recorded events

After timing, the benchmark looks at headshot kills without recorded penetration during live play. At one tick before each kill it checks whether the victim lies in the attacker's horizontal cone. It repeats the same test facing the opposite way. This can reveal a reversed axis or a yaw convention error. The latest valid position may be up to four ticks before the event.

Across the seven recordings used to check map alignment, all 408 eligible headshots had both players available. All 408 victims fell inside the original cone and none inside the reversed cone. The static eye-to-eye ray was clear for 397. The remaining eleven illustrate why a single ray at a sampled tick cannot establish that a shot was impossible.

The smoke approximation marked 32 of these rays. The demos marked 34 kills as through smoke. Only 22 events matched both descriptions. Treat a smoke overlay as an estimate. The recorded kill flag is a separate fact.

## Reference measurements

Blood 0.0.19 release tests on an 18-core Apple M5 Max with 128 GiB, macOS 26.5.2 and AWPy 2000951. One local recording per map, sampled every four ticks. Load time is one observation including asset discovery, decoding and the parallel visibility index build. File system caches were warm. The moment count applies to sight and both control queries. Fan and route counts exclude unavailable results.

| Map | Moments | Usable reach sources | Fans | Routes | Load (ms) | Sight p95 (µs) | Fan p95 (µs) | Route p95 (µs) | Vision p95 (ms) | Reach p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Mirage | 216 | 1,504 / 1,868 | 209 | 145 | 3.79 | 1.58 | 124 | 64 | 1.08 | 0.20 |
| Nuke | 168 | 1,056 / 1,319 | 165 | 101 | 4.89 | 1.54 | 124 | 84 | 1.44 | 0.22 |
| Inferno | 191 | 1,295 / 1,614 | 187 | 119 | 37.79 | 2.33 | 137 | 77 | 1.08 | 0.21 |
| Ancient | 168 | 1,155 / 1,389 | 163 | 115 | 23.84 | 1.58 | 144 | 61 | 1.75 | 0.15 |
| Cache | 204 | 1,372 / 1,669 | 196 | 128 | 15.30 | 1.00 | 125 | 64 | 1.62 | 0.15 |
| Dust II | 226 | 1,509 / 1,846 | 215 | 140 | 11.42 | 1.13 | 126 | 64 | 0.79 | 0.17 |
| Anubis | 275 | 1,885 / 2,232 | 269 | 198 | 20.57 | 2.13 | 143 | 68 | 1.18 | 0.19 |

System load matters. A separate run during concurrent builds reached 36.7 ms p95 for Inferno vision control, with a 1.02 ms median. These figures measure individual queries. They do not predict the display frame rate.

The seven-map alignment and event checks exercised 1,448 moments, 1,404 view fans and 946 available routes. The alignment check itself took 0.30–0.42 ms per recording after loading. Separate asset probes loaded 22 local AWPy navigation and geometry pairs and 11 MBTR geometry files.

The fan uses Bloodhound's triangle cache for rays from a shared origin. In a separate comparison all 68,796 endpoints matched the uncached calculation exactly. With the cached version timed first, median fan latency ranged from 65 to 97 µs across maps. The uncached version took 108 to 142 µs. Reversing the order also favored the cached version on every map.
