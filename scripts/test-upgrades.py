#!/usr/bin/env python3
"""Restore private SQLite backups and interrupt real Deadeye upgrades on macOS."""

from contextlib import closing
import hashlib
import os
from pathlib import Path
import resource
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile


DB = "library.sqlite3"
PLAYER = "18446744073709551614"


def require(ok, message):
    if not ok:
        raise SystemExit("Upgrade test failed. " + message)


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            result.update(block)
    return result.digest()


def run(home, *args, limit=None, expected=b"duplicate"):
    def cap_writes():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    binary = os.environ.get("DEADEYE_EXE", Path(__file__).resolve().parents[1] / "deadeye")
    result = subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", binary, *args],
        env=dict(os.environ, DEADEYE_HOME=str(home)), capture_output=True, timeout=90,
        preexec_fn=cap_writes if limit else None)
    if limit:
        require(result.returncode == 2 and not result.stdout
                and result.stderr.strip() == b"Could not open the import library.",
                "Interrupted migration did not stop before import.")
    elif args[0] == "--check-library":
        require(result.returncode == 0 and result.stdout.strip() == b"Library integrity check passed.",
                "Library inspection failed.")
    else:
        lines = (result.stdout + result.stderr).splitlines()
        statuses = [line.split()[0] for line in lines if line.startswith((b"ready ", b"duplicate ", b"failed "))]
        require(result.returncode == 0 and statuses == [expected],
                "Expected one successful import with the correct identity.")


def state(db, version, path):
    require(db.execute("PRAGMA user_version").fetchone() == (version,), "Wrong schema version.")
    require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "SQLite integrity check failed.")
    require(not db.execute("PRAGMA foreign_key_check").fetchall(), "Orphaned row.")
    require(db.execute("SELECT path FROM matches").fetchall() == [(str(path),)], "Wrong match count or path.")
    name = "player_name" if version >= 4 else "''"
    return (db.execute("SELECT digest,favorite,tick,player,reviewed FROM matches").fetchall(),
            db.execute(f"SELECT id,digest,tick,player,round_no,body,{name} FROM notes ORDER BY id").fetchall(),
            db.execute("SELECT name,value FROM settings ORDER BY name").fetchall())


def schema(db):
    return db.execute("SELECT name,sql FROM sqlite_schema ORDER BY name").fetchall()


def snapshot(folder):
    return {p.name: digest(p) for p in folder.iterdir()}


def backup_fixture(seed, folder, version, old_path):
    # Project the actual imported match onto each historical schema.
    dbfile = folder / DB
    shutil.copyfile(seed / DB, dbfile)
    with closing(sqlite3.connect(dbfile)) as db:
        if version < 4:
            db.execute("ALTER TABLE notes DROP COLUMN player_name")
            # Spread sqlite_schema over multiple pages so even v3's one
            # ALTER and version bump must publish more than one WAL frame.
            db.executescript("PRAGMA journal_mode=DELETE; PRAGMA page_size=1024; VACUUM; PRAGMA journal_mode=WAL;")
        if version < 3:
            db.execute("ALTER TABLE matches DROP COLUMN build")
        if version < 2:
            db.execute("DROP INDEX matches_by_review")
            for column in ("round_seconds", "bomb_seconds", "partial"):
                db.execute(f"ALTER TABLE matches DROP COLUMN {column}")
        db.execute(f"PRAGMA user_version={version}")
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        stale = state(db, version, old_path)
        db.execute("UPDATE matches SET favorite=1,tick=2201,player=?,reviewed=73", (PLAYER,))
        db.execute("INSERT INTO notes(id,digest,tick,player,round_no,body) "
                   "SELECT 17,digest,1789,?,1,'Rotate → B' FROM matches", (PLAYER,))
        if version == 4:
            db.execute("UPDATE notes SET player_name='Sample'")
        db.execute("INSERT INTO settings VALUES ('names','off')")
        db.commit()
        saved = state(db, version, old_path)
        require(len(saved[1]) == 1 and saved[0] != stale[0] and saved[2] != stale[2], "Missing fixture data.")

        # No other writers. Keep this idle connection open solely to retain the
        # committed WAL until all files have been copied into the backup.
        require((folder / (DB + "-wal")).stat().st_size > 0, "Expected committed WAL.")
        backup = folder / "backup"
        backup.mkdir()
        for file in folder.glob(DB + "*"):
            shutil.copyfile(file, backup / file.name)
    return backup, saved, stale


def interrupt(home, version, saved, old_path, moved, complete_frames):
    wal = home / (DB + "-wal")
    with closing(sqlite3.connect(home / DB)) as db:
        require(state(db, version, old_path) == saved, "Restore lost review state.")
        before = schema(db)
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        require(wal.stat().st_size == 0, "Could not isolate migration writes.")
        # Skip the WAL header and any complete frames. Cut the next frame
        # halfway through its page, after the 24-byte frame header.
        page = db.execute("PRAGMA page_size").fetchone()[0]
        limit = 32 + complete_frames * (24 + page) + 24 + page // 2
        run(home, "--import", moved, "--profile-json", limit=limit)
        data = wal.read_bytes()
        require(len(data) == limit and int.from_bytes(data[8:12], "big") == page,
                "Did not interrupt the expected migration frame.")
        if complete_frames:
            # The first frame contains an updated page but no commit marker.
            number = int.from_bytes(data[32:36], "big")
            previous = (home / DB).read_bytes()[(number - 1) * page:number * page]
            require(number > 0 and data[36:40] == bytes(4) and data[56:56 + page] != previous,
                    "Expected an uncommitted migration page.")
        require(state(db, version, old_path) == saved, "Failed upgrade changed saved data.")
        require(schema(db) == before, "Partial schema change survived a failed migration.")
    with closing(sqlite3.connect(home / DB)) as db:
        require(schema(db) == before and state(db, version, old_path) == saved,
                "Reopening exposed an interrupted upgrade.")


def test(source, root):
    original = digest(source)
    demo = root / "before.dem"
    shutil.copyfile(source, demo)
    demo.chmod(0o400)
    seed = root / "seed"
    run(seed, "--import", demo, expected=b"ready")
    with closing(sqlite3.connect(seed / DB)) as db:
        key = db.execute("SELECT digest FROM matches").fetchone()[0]
        metadata = db.execute("SELECT round_seconds,bomb_seconds,partial,build FROM matches").fetchall()
    cache = Path("cache") / (key + ".bhc")
    replay = digest(seed / cache)
    moved = demo.rename(root / "after.dem")
    for version in range(1, 5):
        folder = root / f"v{version}"
        folder.mkdir()
        backup, saved, stale = backup_fixture(seed, folder, version, demo)
        untouched = snapshot(backup)

        # A database-only copy can be internally consistent and still lose the
        # most recent review. Demand the exact earlier state as a negative control.
        incomplete = folder / "omitted-wal"
        incomplete.mkdir()
        shutil.copyfile(backup / DB, incomplete / DB)
        run(incomplete, "--check-library")
        with closing(sqlite3.connect(incomplete / DB)) as db:
            require(state(db, version, demo) == stale and not stale[1], "Expected stale backup without WAL.")

        home = folder / "restored"
        shutil.copytree(backup, home)
        run(home, "--check-library")
        if version < 4:
            for complete_frames in (0, 1):
                interrupt(home, version, saved, demo, moved, complete_frames)
        else:
            with closing(sqlite3.connect(home / DB)) as db:
                require(state(db, version, demo) == saved, "Restore lost review state.")
        require(not any((home / "cache").glob("*.bhc")), "Expected no replay cache before retry.")
        for _ in range(2):
            run(home, "--import", moved)
            run(home, "--check-library")
            with closing(sqlite3.connect(home / DB)) as db:
                require(state(db, 4, moved) == saved, "Upgrade or repeated import changed review state.")
                require(db.execute("SELECT round_seconds,bomb_seconds,partial,build FROM matches").fetchall() == metadata,
                        "Reimport did not restore current recording metadata.")
                require(db.execute("SELECT 1 FROM sqlite_schema WHERE name='matches_by_review'").fetchone(),
                        "Missing review order index.")
            require(digest(home / cache) == replay, "Rebuilt replay differs from the original.")
        require(snapshot(backup) == untouched, "Restore altered the backup.")
        print(f"Verified v{version} restore, omitted-WAL control, relocation, cache rebuild and repeat import.")
    require(digest(source) == original == digest(moved), "Recording changed.")


if __name__ == "__main__":
    if sys.platform != "darwin" or len(sys.argv) != 2 or not Path(sys.argv[1]).is_file():
        raise SystemExit("Usage on macOS: scripts/test-upgrades.py /path/to/complete.dem")
    with tempfile.TemporaryDirectory(prefix="deadeye-upgrades-") as directory:
        test(Path(sys.argv[1]), Path(directory))
    print("First- and second-frame interruptions rolled back for v1, v2 and v3. All retries succeeded.")
