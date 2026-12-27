# Match library and recovery

On macOS, Deadeye stores the library under `~/Library/Application Support/Deadeye`. Set `DEADEYE_HOME` to a private local directory to use a separate library. Each library works offline. Keep the directory private because it contains player names and identifiers, source paths, notes and recorded match data. Deadeye does not encrypt it.

## Keep your reviews

- **Move a recording.** Import the same bytes from the new location. Deadeye updates the path and metadata while keeping favorites, bookmarks and playback position. Different recordings at the same path have separate entries.
- **Recover disk space.** Clear the replay cache for a match. Keep the original demo so Deadeye can rebuild the cache. Bookmarks and preferences remain in the database.
- **Remove a match.** Confirming removal discards the library entry, its bookmarks and its cache. The original demo stays in place. Importing it again cannot restore discarded notes.
- **Make a backup.** Quit Deadeye first. Copy `library.sqlite3` together with any `library.sqlite3-wal`, `library.sqlite3-shm` and `library.sqlite3-journal` files present. Back up your original demos separately. The `cache/` directory is optional if you have the originals.
- **Restore a backup.** With Deadeye closed, preserve the current directory, restore the backup into an empty directory and launch with `DEADEYE_HOME` pointing there. Reimport relocated demos. Keep files from each backup together to avoid mixing a database with a different transaction log.

The date shown in the library is the source file's modification date in UTC. A missing date stays blank. Case-insensitive search matches every term against the map, teams, player names, file name and date. Try a map name and a month such as `nuke 2025-04`. [Import and recovery](import.md) describes how Deadeye identifies duplicates and what the player search index includes.

Deadeye remembers the search text, selected map, Favorites filter and sort order when you quit normally. Clear the search before quitting if you prefer to start with an empty field. If a map disappears from the library, Deadeye drops that map filter on relaunch. An empty library keeps only the sort order so the next recording will be visible.

## Database design

[The catalog](../app/library.blood) uses Blood's `bsqlite` package. Only the desktop process writes the database. It reads the match list, notes and settings in one transaction, prepares searchable text once per snapshot and sorts indices into that snapshot. Browsing the list does not read any replay files.

| Table | Contents |
| --- | --- |
| `matches` | One row per content fingerprint, with source metadata, searchable names, scores, rounds, game build, recorded clock settings, completeness, favorite and resume state. |
| `notes` | Bookmark ID, match fingerprint, recorded round number, exact tick, optional player and text. An empty note still marks a moment. Editing changes only the text. |
| `settings` | Preferences and asset locations as name and value pairs. |

The [library filters](../app/filter_settings.blood) share one JSON setting, `library-filters-v1`. A single update saves all four values together. Unchanged settings need no write. A damaged filter setting falls back to the default view.

Player identifiers use decimal text to preserve the full unsigned 64-bit range. Zero means no player is selected. The cursor update stores tick, player and the next review sequence number in one transaction. Review order survives clock changes. Foreign keys protect bookmarks from accidental match deletion. Explicit removal deletes the notes and match in a single transaction.

On macOS, each connection enables foreign keys and uses a fully synchronized write-ahead log. A committed change can still reside in the log. Never discard it as cached replay data. Windows uses the package's default journal mode and remains unverified.

### Schema upgrades

Deadeye identifies its SQLite files with application ID `0x44455945` and tracks the schema in `user_version`. It initializes an empty database and applies all pending upgrades in one transaction. An unrelated database, malformed file or newer version produces an error. Keep a copy of an unreadable library before attempting recovery. For a newer schema, reopen it with a version of Deadeye that supports it.

| Version | Change |
| --- | --- |
| 1 | Create the three tables and index bookmarks by match. |
| 2 | Add round and bomb durations, a partial-data flag and a review order index. Earlier entries default to unknown timers and partial data. |
| 3 | Store the game build. Zero means unknown. Reimporting refreshes derived metadata. |
| 4 | Save the player’s display name with new bookmarks. When a review is saved, older bookmarks get any missing names from that recording’s roster. The original identifier remains the key for restoring focus. |

## Planned analytical store (`analytics.duckdb`)

To support cross-match analytics, opponent scouting, and multi-demo rollups without bloating `library.sqlite3` or putting SQL in the 2D/3D playback loop, Deadeye pairs `library.sqlite3` with a sibling DuckDB file (`analytics.duckdb`) inside the same library directory (tracked in `wcygan/deadeye#12`):

- **Strict ownership boundary:** `library.sqlite3` remains the sole durable store for user-authored state (`matches`, `notes`, `settings`, and planned `saved_lineups` / `playbook_labels`). `analytics.duckdb` holds **only** derived, rebuildable Bloodhound Layer-2 columnar tables (`shot_outcomes`, `kill_credits`, `death_responses`, `round_buys`, `drop_edges`, `utility_effects`, `pairwise_matrix`, `spatial_role_features`, `utility_sequences`, `site_timings`).
- **Zero-lock worker handoff:** `--ingest` child processes never open `analytics.duckdb` or `library.sqlite3`. Each child writes immutable `cache/<fingerprint>.bhc` (BHND v3) and staged per-match columnar output under `staging/<fingerprint>/`. The main process bulk-appends staged data into `analytics.duckdb`, removes the staged files, and records `analytics_schema_ver` in `library.sqlite3`.
- **Native cross-store joins:** Analytical queries run in DuckDB with `ATTACH 'library.sqlite3' AS catalog (TYPE SQLITE, READ_ONLY)` so user notes, favorites, and playbook labels join directly against derived match tables without app-layer join code.
- **Backup & recovery:** Backup rules stay unchanged — `library.sqlite3` (with its `-wal`/`-shm` files) is the only database that must be backed up. Like `cache/`, `analytics.duckdb` and `staging/` are disposable and can be deleted or rebuilt from `.bhc` caches / original demos whenever `analytics_schema_ver` advances.
- **No SQL in the frame loop:** 2D/3D replay scrubbing, fog-of-war playback, and map-sandbox simulations read BHND v3 `CacheView` (`cache/`) and persistent Bloodhound spatial handles directly.

## Verification

Run [the storage tests](../app/library_tests.blood) from the repository root. The real-demo check needs a complete local recording with a recorded player death. Without that environment variable, the test exercises synthetic worker metadata only.

```sh
blood test app/library_tests.blood --show-output
blood test app/filter_settings_tests.blood --show-output
DEADEYE_TEST_DEMO="$demo" blood test --release --show-output --timeout 120 -k 'a real death bookmark'
DEADEYE_LIBRARY_BENCH=5000 blood test --release --show-output --timeout 120 -k 'library scale'
```

The real-demo check saves a death, clears the replay cache, imports the recording again and compares the restored match, score, player, round, tick, death state and available position. It also checks the original file's metadata. This passed with three local demos of 18, 24 and 22 rounds.

The following release measurements used Blood 0.0.19 on an Apple M5 Max with 128 GiB of memory and macOS 26.5.2. Each run loaded a newly seeded on-disk catalog once and measured 100 sorts, searches and cursor commits. The two-term search selected half the rows. Times are in milliseconds. The 5,000-row ranges span three runs. The other sizes each had one run.

| Matches | Load metadata | Sort p95 | Search and sort p95 | Save cursor p95 |
| ---: | ---: | ---: | ---: | ---: |
| 200 | 0.905 | 0.007 | 0.017 | 1.517 |
| 5,000 | 6.060–7.861 | 0.315–0.401 | 0.537–1.189 | 7.120–18.889 |
| 10,000 | 10.940 | 0.623 | 1.062 | 9.534 |

These are synthetic catalog measurements with a warm filesystem cache, two maps and ten names per match. They exclude UI layout, demo parsing and replay decoding. Cursor commits include opening and closing the database, so disk and system load affect them. An earlier 5,000-row run under heavy concurrent load reached 58.86 ms at p95.

A separate command-line probe used `blood build --opt 3 --lto thin` and measured the peak memory footprint reported by macOS `/usr/bin/time -l`. A fresh process calling `deadeye.library.load` peaked at 2.3 MiB with an empty catalog, 28.6 MiB with 10,000 matches and 50.8 MiB with 10,000 matches plus one 512-byte bookmark per match. Replacing the same in-memory catalog 500 times and searching after each reload peaked at 69.1 MiB without bookmarks. These figures exclude the desktop window and active replay.
