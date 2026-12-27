# Working on Deadeye

The release test is a real offline review. Import a local CS2 demo, find a player, select a death, watch the five seconds leading to it, change perspective and restore a saved note after a restart. A build alone does not test this.

- Work in this repository. Never change a recording or another application's library. Keep demos, derived match data, screenshots containing names, map art, geometry, machine paths and binaries out of version control. Use an isolated data directory for tests.
- Write the application in Blood. Use the GitHub dependency and lockfile for Bloodhound. Inspect the fetched public API under the package cache when uncertain. No parser forks, path dependencies or shared workspace. Platform bridges belong in native/ and must have narrow interfaces.
- Treat a tick in one recording as the authoritative position. Preserve exact event ticks, exclude unavailable data and test boundary cases. Keep recorded facts, estimates, geometry and coaching interpretations distinct. See ARCHITECTURE.md.
- Read design/README.md before changing a screen. Use graphite surfaces, crimson branding, an apricot action, tabular numbers, and CT circles versus T squares. Prioritize the radar. Validate the smallest window and a Retina capture, including long names and missing assets.
- Use blood test in the development loop. See TESTING.md for the complete gate and real-file checks. Keep PLAN.md and the user guide aligned with observable behavior.
- Do not commit, push, publish, sign with a distribution identity, or modify another repository without explicit user approval.
