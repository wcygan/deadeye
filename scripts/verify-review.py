#!/usr/bin/env python3
"""Exercise a real offline release, including restarts and bookmark recovery.

Use a 64 Hz demo with a full five-second lead-in and installed map assets.
All private state, including live screenshots and control replies, is temporary.
"""
import argparse
from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]
NOTE = "Check the rotation — 左"


def check(ok, message):
    if not ok:
        raise SystemExit(message)


def checksum(path):
    digest = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(block)
    return digest.digest()


def verify(args, folder):
    exe = Path(os.environ.get("DEADEYE_EXE", ROOT / "deadeye")).resolve()
    home = folder / "home"
    db = home / "library.sqlite3"
    env = dict(os.environ, DEADEYE_HOME=str(home), DEADEYE_CTL_TIMEOUT_MS="8000")
    sandbox = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", str(exe)]
    check(exe.is_file() and args.demo.is_file(), "Build the release and supply one real demo.")
    source = checksum(args.demo)
    result = subprocess.run(sandbox + ["--import", str(args.demo.resolve()), "--profile-json",
                                       "--trace", str(folder / "import.json")],
                            env=env, capture_output=True, timeout=90)
    check(result.returncode == 0, "Offline import failed.")

    def control(*parts, expected_error=None):
        r = subprocess.run([str(ROOT / "scripts/ctl.sh"), *map(str, parts)],
                           capture_output=True, env=env, timeout=15)
        check(r.returncode == 0 and r.stdout, f"Control {parts[0]} failed.")
        reply = json.loads(r.stdout)
        check("state" in reply, "Missing live command state.")
        if expected_error is None:
            check(reply.get("ok"), f"Live command {parts[1] if parts[0] == 'review' else parts[0]} was rejected.")
        else:
            check(reply.get("ok") is False and reply.get("message") == expected_error,
                  "Deadeye did not report the rejected bookmark save.")
        return reply

    def ready(page, rendered=False):
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            reply = control("state")
            if reply["state"]["page"] == page and (not rendered or reply["view_ready"]):
                return reply["state"]
            time.sleep(0.05)
        raise SystemExit(f"Timed out waiting for {page}. Check the demo and installed assets.")

    @contextmanager
    def window(*options):
        app = subprocess.Popen(sandbox + ["--dev", *options], env=env,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            yield
            control("quit")
            check(app.wait(timeout=10) == 0, "Deadeye failed to close cleanly.")
        finally:
            if app.poll() is None:
                app.terminate()
                app.wait(timeout=10)

    def shot(name):
        file = folder / (name + ".png")
        control("screenshot", file)
        with file.open("rb") as f:
            header = f.read(24)
        check(header[:8] == b"\x89PNG\r\n\x1a\n", "Invalid live capture.")
        return header[16:24]

    def review(action, *args):
        return control("review", action, *args)["state"]

    def same(state, original):
        check(all(state[k] == original[k] for k in ("key", "player", "round", "tick"))
              and not state["running"], "Recording, player, round, tick or paused state changed.")

    with window("--no-restore", "--page", "overview", "--width", str(args.width),
                "--height", "700" if args.width == 1080 else "900"):
        ready("overview")
        player = review("player", args.player)
        shot("deaths")
        lead = review("death", args.death)
        check(lead["player"] == player["player"] != 0 and lead["page"] == "radar", "Wrong player or page.")
        event = review("event")
        check(event["tick"] - lead["tick"] == 320, "Choose a death with a full five-second lead-in.")
        same(review("lead"), lead)
        same(ready("radar", True), lead)
        size = shot("lead")
        control("play")
        time.sleep(2.5)
        mid = control("state")["state"]
        check(mid["running"] and lead["tick"] < mid["tick"] < event["tick"], "Replay did not advance.")
        time.sleep(2.5)
        check(control("pause")["state"]["tick"] >= event["tick"], "Replay stopped before the death.")
        same(review("event"), event)
        same(review("switch"), event)
        ready("world")
        control("camera", "follow")
        same(ready("world", True), event)
        check(shot("follow") == size, "Follow changed the viewport.")
        same(review("lead"), lead)
        control("camera", "eyes")
        same(ready("world", True), lead)
        check(shot("eyes") == size, "Eyes changed the viewport.")
        same(review("event"), event)
        check(not control("state")["view_ready"], "Eliminated Eyes showed a stale frame.")
        control("camera", "follow")
        same(ready("world", True), event)
        same(review("mark"), event)
        review("note", NOTE)
        shot("note")
        # Commit the trigger before pressing Save so the app sees the fault.
        with closing(sqlite3.connect(db.as_uri() + "?mode=rw", uri=True, isolation_level=None)) as conn:
            conn.execute("""CREATE TRIGGER reject_bookmark BEFORE INSERT ON notes
                            BEGIN SELECT RAISE(ABORT, 'test write failure'); END""")
            try:
                rejected = control("review", "save", expected_error="Review action failed")
                same(rejected["state"], event)
                check(conn.execute("SELECT count(*) FROM notes").fetchone() == (0,),
                      "A rejected save left a bookmark behind.")
                shot("save-failed")
            finally:
                conn.execute("DROP TRIGGER reject_bookmark")
        # Retry without reopening the editor or retyping the draft.
        same(review("save"), event)

    def check_library():
        # SQLite may need to recreate WAL sidecars after a clean exit.
        # Open only the existing disposable database and forbid SQL writes.
        with closing(sqlite3.connect(db.as_uri() + "?mode=rw", uri=True)) as conn:
            conn.execute("PRAGMA query_only=ON")
            matches = conn.execute("SELECT digest,player,tick FROM matches").fetchall()
            check(len(matches) == 1 and matches[0][0] == event["key"],
                  "Expected only the original match.")
            rows = conn.execute("SELECT digest,player,round_no,tick,body FROM notes").fetchall()
            check(rows == [(event["key"], str(event["player"]), event["round"], event["tick"], NOTE)],
                  "Saved note did not match the selected event.")
            check(conn.execute("PRAGMA integrity_check").fetchone() == ("ok",), "SQLite integrity check failed.")
            return matches[0][1:]

    check_library()
    with window():
        restored = ready("world", True)
        same(restored, event)
        check(restored["camera"] == "follow", "Wrong camera after restart.")
        same(review("switch"), event)
        control("seek", "--tick", lead["tick"], "--slot", 2 if args.player == 1 else 1)
        control("go", "saved")
        ready("saved")
        shot("bookmarks")
        review("bookmark", 1)
        same(ready("radar", True), event)
    with window("--no-restore", "--page", "saved"):
        ready("saved")
        review("bookmark", 1)
        same(ready("radar", True), event)
        # Leave the last review position somewhere other than the bookmark.
        control("seek", "--tick", lead["tick"], "--slot", 2 if args.player == 1 else 1)
    resume_player, resume_tick = check_library()
    check(resume_player != str(event["player"]) and resume_tick == lead["tick"], "Resume position did not change.")

    # Keep the version tag intact to bypass the startup version scan.
    caches = list((home / "cache").glob("*.bhc"))
    check(len(caches) == 1 and caches[0].name == event["key"] + ".bhc"
          and not caches[0].is_symlink() and caches[0].stat().st_nlink == 1, "Unexpected replay cache.")
    cache = caches[0]
    original = checksum(cache)
    with cache.open("r+b") as f:
        offset = cache.stat().st_size // 2
        f.seek(offset)
        byte = f.read(1)[0]
        f.seek(offset)
        f.write(bytes([byte ^ 1]))
    with window("--no-restore", "--page", "saved"):
        ready("saved")
        check(checksum(cache) != original, "Expected a damaged cache before opening the bookmark.")
        review("bookmark", 1)
        same(ready("radar", True), event)
    check(checksum(cache) == original, "Rebuild did not restore the replay cache.")
    check_library()
    check(checksum(args.demo) == source, "Source demo changed.")
    print("Passed offline review, 320-tick lead-in, 2D, Follow, Eyes, rejected save and retry, three restarts, "
          "bookmark recovery, SQLite integrity and source checksum.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("demo", type=Path)
    parser.add_argument("--player", type=int, default=1)
    parser.add_argument("--death", type=int, default=1)
    parser.add_argument("--width", type=int, choices=(1080, 1440), default=1080)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="deadeye-review-") as scratch:
        verify(parser.parse_args(), Path(scratch).resolve())
