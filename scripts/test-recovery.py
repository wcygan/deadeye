#!/usr/bin/env python3
"""Force a short SQLite WAL write during a cached reimport on macOS."""

import hashlib
import os
from contextlib import closing
from pathlib import Path
import resource
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile


def require(condition, message):
    if not condition:
        raise SystemExit("Recovery test failed. " + message)


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.digest()


def run_import(binary, home, demo, status, limit=None):
    def cap_writes():
        # Only this child and its workers see the limit. Return a write error
        # to SQLite instead of killing the writer with SIGXFSZ.
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    result = subprocess.run(
        ["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)",
         binary, "--import", demo],
        env=dict(os.environ, DEADEYE_HOME=str(home)),
        preexec_fn=cap_writes if limit else None, capture_output=True, timeout=60,
    )
    # Keep private CLI output out of the test log.
    lines = (result.stdout + result.stderr).splitlines()
    outcomes = [line for line in lines if line.startswith((b"ready ", b"duplicate ", b"failed "))]
    require(result.returncode == (2 if limit else 0) and len(outcomes) == 1 and outcomes[0].startswith(status + b" "),
            f"Expected one {status.decode()} result (exit {result.returncode}).")
    if limit:
        require(outcomes[0].partition(b" ")[2].strip() in (
            b"Cannot access the library. Check that the application folder is writable.",
            b"The library is full. Free up disk space and try again.",
        ), "Expected an actionable library write error.")


def snapshot(db, path):
    require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "Integrity check failed.")
    require(not db.execute("PRAGMA foreign_key_check").fetchall(), "Orphaned row.")
    require(db.execute("SELECT path FROM matches").fetchall() == [(str(path),)], "Wrong recording location or count.")
    return (db.execute("SELECT digest, favorite, tick, player, reviewed FROM matches").fetchall(),
            db.execute("SELECT * FROM notes ORDER BY id").fetchall(),
            db.execute("SELECT * FROM settings ORDER BY name").fetchall())


def test(source, root):
    binary = root / "deadeye"
    shutil.copy(os.environ.get("DEADEYE_EXE", Path(__file__).resolve().parents[1] / "deadeye"), binary)
    original = checksum(source)
    demo = root / "first.dem"
    shutil.copyfile(source, demo)
    demo.chmod(0o400)
    home = root / "library"
    database = home / "library.sqlite3"
    wal = home / "library.sqlite3-wal"
    run_import(binary, home, demo, b"ready")

    # Keep shared memory allocated and the WAL observable after child exit.
    # Reusing the cache avoids hitting the file limit during cache generation.
    with closing(sqlite3.connect(database)) as db:
        db.executescript("""
            UPDATE matches SET favorite=1, tick=123, player='42', reviewed=1;
            INSERT INTO notes(digest,tick,player,round_no,body,player_name)
                SELECT digest,123,'42',1,'Saved before failure','Test' FROM matches;
            INSERT INTO settings VALUES('recovery_test','saved');
        """)
        before = snapshot(db, demo)
        page_size = db.execute("PRAGMA page_size").fetchone()[0]
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        require(wal.stat().st_size == 0, "WAL was not empty.")
        moved = demo.rename(root / "moved.dem")
        run_import(binary, home, moved, b"failed", page_size)
        # WAL header + frame header + page cannot fit in one page.
        require(wal.stat().st_size == page_size, "Did not reach the intended partial WAL write.")
        require(snapshot(db, demo) == before, "Failed write changed saved data.")

    with closing(sqlite3.connect(database)) as db:
        require(snapshot(db, demo) == before, "Reopening changed saved data.")
    run_import(binary, home, moved, b"duplicate")
    with closing(sqlite3.connect(database)) as db:
        require(snapshot(db, moved) == before, "Retry changed saved data.")
    require(checksum(moved) == original == checksum(source), "Recording changed.")


if __name__ == "__main__":
    if sys.platform != "darwin" or len(sys.argv) != 2 or not Path(sys.argv[1]).is_file():
        raise SystemExit("Usage on macOS: scripts/test-recovery.py /path/to/complete.dem")
    with tempfile.TemporaryDirectory(prefix="deadeye-recovery-") as directory:
        test(Path(sys.argv[1]), Path(directory).resolve())
    print("Partial WAL write rejected. Saved state survived reopening and one retry relinked the demo.")
