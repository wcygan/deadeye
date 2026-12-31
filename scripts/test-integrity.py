#!/usr/bin/env python3
"""Check Deadeye's library diagnostics offline using only temporary fixtures."""

from contextlib import closing
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile


def require(condition, message):
    if not condition:
        raise SystemExit("Library check failed. " + message)


def test(root):
    exe = Path(os.environ.get("DEADEYE_EXE", Path(__file__).resolve().parents[1] / "deadeye")).resolve()
    demo = root / "private-marker.dem"
    demo.write_bytes(b"invalid demo")

    def run(home, *args):
        result = subprocess.run(
            ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", exe, *args],
            env=dict(os.environ, DEADEYE_HOME=str(home)), capture_output=True, timeout=30)
        output = result.stdout + result.stderr
        require(b"private-marker" not in output and os.fsencode(root) not in output,
                "Diagnostic included private data.")
        return result

    def check(db, healthy=False, preflight=False):
        before = db.read_bytes() if db.exists() else None
        result = run(db.parent, "--check-library")
        if healthy:
            ok = result.returncode == 0 and result.stdout.strip() == b"Library integrity check passed."
        else:
            ok = result.returncode == 1 and not result.stdout and result.stderr.strip()
        require(ok, f"Unexpected check result for {db.parent.name}.")
        if preflight:
            result = run(db.parent, "--import", demo, "--profile-json")
            require(result.returncode == 2 and not result.stdout
                    and result.stderr.strip() == b"Could not open the import library.",
                    f"Import passed preflight for {db.parent.name}.")
            require(not (db.parent / "cache").exists() and not (db.parent / "jobs").exists(),
                    "Import created worker directories before rejecting the library.")
        require((db.read_bytes() if db.exists() else None) == before, "Database bytes changed.")

    # A failed parse creates a real, empty Deadeye schema without requiring a recording.
    seed = root / "seed" / "library.sqlite3"
    result = run(seed.parent, "--import", demo, "--profile-json")
    require(result.returncode == 2 and seed.exists(), "Cannot initialize test schema.")
    with closing(sqlite3.connect(seed)) as con:
        con.execute("INSERT INTO settings VALUES('fixture', 'private-marker')")
        con.commit()
        page = con.execute("SELECT rootpage FROM sqlite_schema WHERE name='sqlite_autoindex_settings_1'").fetchone()[0]
        size = con.execute("PRAGMA page_size").fetchone()[0]

    def fixture(name):
        folder = root / name
        folder.mkdir()
        db = folder / seed.name
        db.write_bytes(seed.read_bytes())
        return db

    offset = (page - 1) * size
    missing = root / "missing"
    check(missing / seed.name)
    result = run(missing, "--check-library", "--import", demo)
    require(result.returncode == 2 and not missing.exists(), "Check created a missing library or accepted extra arguments.")
    check(fixture("healthy"), healthy=True)
    truncated = fixture("truncated")
    with truncated.open("r+b") as file:
        file.truncate(size // 2)
    check(truncated, preflight=True)

    damaged = fixture("damaged")
    # Ordinary table scans still work. The settings index has a broken page header.
    with damaged.open("r+b") as file:
        file.seek(offset)
        file.write(b"\x00")
    check(damaged, preflight=True)

    # A structurally valid but stale index needs the full integrity check.
    stale = fixture("stale")
    with stale.open("r+b") as file:
        file.seek(offset)
        block = file.read(size)
        require(block.count(b"fixture") == 1, "Missing index entry.")
        file.seek(offset)
        file.write(block.replace(b"fixture", b"changed"))
    with closing(sqlite3.connect(stale)) as con:
        require(con.execute("PRAGMA quick_check").fetchall() == [("ok",)]
                and con.execute("PRAGMA integrity_check").fetchall() != [("ok",)],
                "Stale index fixture does not distinguish the two checks.")
    check(stale, preflight=True)
    for name, sql in [("foreign", "PRAGMA application_id=42"), ("future", "PRAGMA user_version=500")]:
        db = fixture(name)
        with closing(sqlite3.connect(db)) as con:
            con.execute(sql)
        check(db, preflight=True)

    # The orphaned bookmark exists only in committed WAL frames.
    # An immutable open that ignored the log would incorrectly report success.
    db = fixture("orphan")
    with closing(sqlite3.connect(db)) as con:
        con.execute("PRAGMA foreign_keys=OFF")
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        con.execute("INSERT INTO settings VALUES('other', 'private-marker')")
        con.commit()
        check(db, healthy=True)
        clean = db.read_bytes()
        con.execute("INSERT INTO notes(digest,tick,player,round_no,body) VALUES(?,1,'1',1,'private-marker')",
                    ("a" * 48,))
        con.commit()
        wal = db.with_suffix(".sqlite3-wal")
        frames = wal.read_bytes()
        require(frames and db.read_bytes() == clean and con.execute("PRAGMA foreign_key_check").fetchone(),
                "Orphan fixture missing from the write-ahead log.")
        check(db, preflight=True)
        require(wal.read_bytes() == frames, "Write-ahead log changed.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="deadeye-integrity-") as folder:
        test(Path(folder).resolve())
    print("Library checks passed for healthy, missing, truncated, damaged, stale index, foreign, future and WAL fixtures.")
