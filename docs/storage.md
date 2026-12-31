# Match library and recovery

On macOS, Deadeye stores the library under `~/Library/Application Support/Deadeye`. Set `DEADEYE_HOME` to a private local directory to use a separate library. Each library works offline. Keep the directory private because it contains player names and identifiers, source paths, notes and recorded match data. Deadeye does not encrypt it.

## Keep your reviews

- **Move a recording.** Import the same bytes from the new location. Deadeye updates the path and metadata while keeping favorites, bookmarks and playback position. Different recordings at the same path have separate entries.
- **Recover disk space.** [Clear one replay cache](guide.md#free-disk-space) after Deadeye verifies the original demo. Keep that file so Deadeye can rebuild the cache. Bookmarks and preferences remain in the database.
- **Remove a match.** Deadeye checks the confirmed bookmark count and the loaded bookmarks against SQLite inside the removal transaction. If bookmarks have changed, it cancels removal so you can review them. Successful removal discards the library entry, its bookmarks and its cache. The original demo stays in place. Importing it again cannot restore discarded notes.
- **Make a backup.** Quit Deadeye first. Copy `library.sqlite3` together with any `library.sqlite3-wal`, `library.sqlite3-shm` and `library.sqlite3-journal` files present. Back up your original demos separately. The `cache/` directory is optional if you have the originals.
- **Restore a backup.** With Deadeye closed, preserve the current directory, restore the backup into an empty directory and launch with `DEADEYE_HOME` pointing there. Reimport relocated demos. Keep files from each backup together to avoid mixing a database with a different transaction log.

The date shown in the library is the source file's modification date in UTC. A missing date stays blank. Case-insensitive search matches every term against the map, teams, player names, file name and date. Try a map name and a month such as `nuke 2025-04`. [Import and recovery](import.md) describes how Deadeye identifies duplicates and what the player search index includes.

Deadeye remembers the search text, selected map, Favorites filter and sort order when you quit normally. Clear the search before quitting if you prefer to start with an empty field. If a map disappears from the library, Deadeye drops that map filter on relaunch. An empty library keeps only the sort order so the next recording will be visible.

## What Settings measures

**Local Folders & Storage** reports file sizes for the SQLite database and its journals and shared memory, replay caches, and files in `maps/` and `maps-v1/`. The scan skips external asset folders, original recordings and symbolic links. If some files cannot be measured, the totals are partial.

The replay total includes recognized cache files without a matching library entry. **Largest replay caches** lists up to three linked matches. A missing, replaced or unreadable recording prevents clearing its cache through this control.

## Check a library

At startup and before a command-line import, Deadeye checks an existing library's identity and schema version, runs SQLite's `integrity_check` and `foreign_key_check`, and reads the catalog. These checks can catch a damaged index or a bookmark pointing to a missing match. Deadeye checks older supported libraries before upgrading them.

To check a library without opening the app, quit Deadeye and run one of these commands from the repository root. The second checks a separate copy.

```sh
./deadeye --check-library
DEADEYE_HOME="/path/to/library-copy" ./deadeye --check-library
```

The check leaves the database and committed changes in the write-ahead log intact. For a read-only backup, copy `library.sqlite3` and all accompanying files into a private, writable folder. Make the copies writable too, since SQLite may need write access for locks and shared memory.

The command prints `Library integrity check passed.` and exits with status 0 on success. It checks only the database. It never creates, upgrades or repairs a library.

If the check fails, confirm the folder and file permissions. The command rejects missing, uninitialized, damaged and unrelated databases. A newer schema requires a compatible version of Deadeye. If you suspect damage, preserve the entire folder and check a separate backup before following the [restore instructions](#keep-your-reviews).

## Database design

[The catalog](../app/library.blood) uses Blood's `bsqlite` package. Only the desktop process writes the database. It opens the library under the writer lock, reads matches, notes and settings in one transaction and builds searchable text. After an import commits, the app replaces only the affected rows and their search text, then sorts the visible indices once. Relinking a match preserves its favorite, review cursor, note count and position in insertion order. Browsing the list does not read any replay files.

| Table | Contents |
| --- | --- |
| `matches` | One row per content fingerprint, with source metadata, searchable names, scores, rounds, game build, recorded clock settings, completeness, favorite and resume state. |
| `notes` | Bookmark ID, match fingerprint, recorded round number, exact tick, optional player and text. An empty note still marks a moment. Editing changes only the text. |
| `settings` | Preferences and asset locations as name and value pairs. |

The [library filters](../app/filter_settings.blood) share one JSON setting, `library-filters-v1`. A single update saves all four values together. Unchanged settings need no write. A damaged filter setting falls back to the default view.

Player identifiers use decimal text to preserve the full unsigned 64-bit range. Zero means no player is selected. The cursor update stores tick, player and the next review sequence number in one transaction. Review order survives clock changes. Foreign keys protect bookmarks from accidental match deletion. Explicit removal deletes the notes and match in a single transaction.

On macOS, each connection enables foreign keys and uses a fully synchronized write-ahead log. A committed change can still reside in the log. Never discard it as cached replay data. Windows uses the package's default journal mode and remains unverified.

### Schema upgrades

On macOS, Deadeye holds the writer lock while it prepares a blank SQLite database in a private temporary file with write-ahead logging enabled. It [renames the file](../native/desktop.m) to `library.sqlite3` using `renameatx_np` with `RENAME_EXCL`, so it cannot overwrite a library that appeared during setup. If setup stops before the schema transaction commits, the next launch can resume from a valid blank database. Deadeye refuses a zero-byte file or a missing database with leftover journal or shared-memory files.

Deadeye identifies its SQLite files with application ID `0x44455945` and tracks the schema in `user_version`. It creates the initial schema and applies pending upgrades in one transaction. An unrelated database, malformed file or newer version produces an error. Keep a copy of an unreadable library before attempting recovery. For a newer schema, reopen it with a version of Deadeye that supports it.

| Version | Change |
| --- | --- |
| 1 | Create the three tables and index bookmarks by match. |
| 2 | Add round and bomb durations, a partial-data flag and a review order index. Earlier entries default to unknown timers and partial data. |
| 3 | Store the game build. Zero means unknown. Reimporting refreshes derived metadata. |
| 4 | Save the player’s display name with new bookmarks. When a review is saved, older bookmarks get any missing names from that recording’s roster. The original identifier remains the key for restoring focus. |

## Planned analytical store (`analytics.duckdb`)

The [planned analytics work](https://github.com/wcygan/deadeye/issues/12) would add `analytics.duckdb` beside `library.sqlite3`. The current app only writes SQLite, job records and file caches. Empty DuckDB timing fields mean the feature is unavailable.

- **Durable state stays in SQLite.** This includes `matches`, `notes`, `settings` and future `saved_lineups` and `playbook_labels`. DuckDB would contain derived Bloodhound tables such as `shot_outcomes`, `kill_credits`, `death_responses`, `round_buys`, `drop_edges`, `utility_effects`, `pairwise_matrix`, `spatial_role_features`, `utility_sequences` and `site_timings`.
- **The main process owns both database connections.** Import workers would publish immutable columnar files under `staging/<fingerprint>/` alongside their existing BHND v3 cache output. The main process would append staged data to DuckDB, remove the staged files and record `analytics_schema_ver` in SQLite.
- **Analytical joins use read-only catalog access.** DuckDB would run `ATTACH 'library.sqlite3' AS catalog (TYPE SQLITE, READ_ONLY)` for joins with favorites, notes and playbook labels.
- **Only SQLite needs a database backup.** Follow the procedure above. Derived tables and staging files must be rebuildable from the original demos or compatible replay caches.
- **The frame loop stays independent of SQL.** A duplicate import uses a bounded BHND `CacheView` for catalog recovery. Opening a replay decodes the full match once. Scrubbing, visibility and map queries use the active match and persistent spatial handles.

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
