#!/usr/bin/env python3
"""Exercise Settings cache removal in a disposable offline library on macOS."""

import argparse
from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]


def check(ok, message):
    if not ok:
        raise SystemExit("Storage check failed. " + message)


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.digest()


def verify(args, folder):
    exe = Path(os.environ.get("DEADEYE_EXE", ROOT / "deadeye")).resolve()
    check(exe.is_file() and args.demo.is_file(), "Build Deadeye and provide a complete demo.")
    home = folder / "library"
    db = home / "library.sqlite3"
    env = dict(os.environ, DEADEYE_HOME=str(home), DEADEYE_CTL_TIMEOUT_MS="8000")
    sandbox = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", exe]
    source = checksum(args.demo)
    demo = folder / "review.dem"
    shutil.copyfile(args.demo, demo)
    demo.chmod(0o400)

    def run_import():
        result = subprocess.run(sandbox + ["--import", demo], env=env, timeout=90, capture_output=True)
        check(result.returncode == 0, "Could not import the private recording.")

    def control(*parts):
        result = subprocess.run([ROOT / "scripts/ctl.sh", *parts], env=env, timeout=15, capture_output=True)
        check(result.returncode == 0 and result.stdout, f"Missing {parts[0]} reply.")
        reply = json.loads(result.stdout)
        check("state" in reply and "ok" in reply, "Missing live window.")
        return reply

    def review(action, *args, protected=False):
        deadline = time.monotonic() + 15
        while True:
            reply = control("review", action, *args)
            if reply["ok"] or reply["message"] != "Checking storage":
                break
            check(time.monotonic() < deadline, "Storage check did not finish.")
            time.sleep(0.05)
        if protected:
            check(not reply["ok"] and reply["message"] == "Cache protected",
                  "Clearing without a source was not explicitly blocked.")
        else:
            check(reply["ok"], f"Review action {action} unavailable.")

    @contextmanager
    def window(page):
        options = ["--dev", "--no-restore", "--page", page, "--width", str(args.width),
                   "--height", "700" if args.width == 1080 else "900"]
        app = subprocess.Popen(sandbox + options, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            state = control("state")
            check(state["ok"] and state["state"]["page"] == page, f"Expected the {page} page.")
            yield
            check(control("quit")["ok"] and app.wait(timeout=12) == 0, "Could not quit cleanly.")
        finally:
            if app.poll() is None:
                app.terminate()
                app.wait(timeout=10)

    run_import()
    uri = db.as_uri() + "?mode=rw"
    with closing(sqlite3.connect(uri, uri=True)) as conn:
        key, = conn.execute("SELECT digest FROM matches").fetchone()
        check(len(key) == 48 and all(c in "0123456789abcdef" for c in key), "Invalid recording key.")
        conn.executescript("""
            UPDATE matches SET favorite=1, tick=123, player='42', reviewed=9;
            INSERT INTO notes(digest,tick,player,round_no,body)
                SELECT digest, 120, '42', 1, 'Keep this moment' FROM matches;
        """)
        notes = conn.execute("SELECT * FROM notes").fetchall()
        check(len(notes) == 1, "Expected one saved bookmark.")

    cache = home / "cache" / (key + ".bhc")
    check(cache.is_file() and not cache.is_symlink(), "No replay cache after import.")
    original = checksum(cache)
    other = cache.parent / "unrelated.txt"
    other.write_bytes(b"keep")
    link = cache.parent / ("f" * 48 + ".bhc")
    link.symlink_to(other)

    def check_state():
        with closing(sqlite3.connect(uri, uri=True)) as conn:
            conn.execute("PRAGMA query_only=ON")
            check(conn.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "SQLite integrity error.")
            check(not conn.execute("PRAGMA foreign_key_check").fetchall(), "Orphaned rows.")
            rows = conn.execute("SELECT digest,path,favorite,tick,player,reviewed FROM matches").fetchall()
            check(rows == [(key, str(demo), 1, 123, "42", 9)], "Changed match or playback state.")
            check(conn.execute("SELECT * FROM notes").fetchall() == notes, "Changed bookmark.")
        check(link.is_symlink() and link.read_bytes() == other.read_bytes() == b"keep",
              "Unrelated files changed.")

    missing = demo.rename(folder / "moved.dem")
    for protected in (True, False):
        if not protected:
            missing.rename(demo)
        with window("settings"):
            review("storage")
            review("cache", "1")
            check(cache.is_file() and checksum(cache) == original, "Cache changed before confirmation.")
            review("clear", protected=protected)
        check_state()
        if protected:
            check(cache.is_file() and checksum(cache) == original, "Lost the only available replay.")
        else:
            check(not os.path.lexists(cache), "Confirmed clear left the replay cache behind.")

    with window("saved"):
        check(not os.path.lexists(cache), "Restart rebuilt a deliberately cleared cache.")
    check_state()
    run_import()
    check_state()
    check(cache.is_file() and checksum(cache) == original, "Reimport did not restore the replay.")
    check(checksum(demo) == source == checksum(args.demo), "Recording bytes changed.")
    print("Passed missing-source protection, confirmed cache removal, restart, bookmark retention and rebuild.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("demo", type=Path)
    parser.add_argument("--width", type=int, choices=(1080, 1440), default=1080)
    with tempfile.TemporaryDirectory(prefix="deadeye-storage-") as scratch:
        verify(parser.parse_args(), Path(scratch).resolve())
