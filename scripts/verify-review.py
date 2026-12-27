#!/usr/bin/env python3
"""Exercise a real offline release, including two process restarts.

Use a 64 Hz demo with a full five-second lead-in and installed map assets.
All private state, including live screenshots and control replies, is temporary.
"""
import argparse
from contextlib import contextmanager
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


def verify(args, folder):
    exe = Path(os.environ.get("DEADEYE_EXE", ROOT / "deadeye")).resolve()
    home = folder / "home"
    env = dict(os.environ, DEADEYE_HOME=str(home), DEADEYE_CTL_TIMEOUT_MS="8000")
    sandbox = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", str(exe)]
    check(exe.is_file() and args.demo.is_file(), "Build the release and supply one real demo.")
    result = subprocess.run(sandbox + ["--import", str(args.demo.resolve()), "--profile-json",
                                       "--trace", str(folder / "import.json")],
                            env=env, capture_output=True, timeout=90)
    check(result.returncode == 0, "Offline import failed.")

    def control(*parts):
        r = subprocess.run([str(ROOT / "scripts/ctl.sh"), *map(str, parts)],
                           capture_output=True, env=env, timeout=15)
        check(r.returncode == 0 and r.stdout, f"Control {parts[0]} failed.")
        reply = json.loads(r.stdout)
        check(reply.get("ok") and "state" in reply, f"Live command {parts[1] if parts[0] == 'review' else parts[0]} was rejected.")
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
        same(review("save"), event)

    db = home / "library.sqlite3"
    with sqlite3.connect(db.as_uri() + "?mode=ro", uri=True) as conn:
        rows = conn.execute("SELECT digest,player,round_no,tick,body FROM notes").fetchall()
        check(rows == [(event["key"], str(event["player"]), event["round"], event["tick"], NOTE)],
              "Saved note did not match the selected event.")
        check(conn.execute("PRAGMA integrity_check").fetchone() == ("ok",), "SQLite integrity check failed.")
    conn.close()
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
    print("Passed offline review, 320-tick lead-in, 2D, Follow, Eyes, note, two restarts and SQLite integrity.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("demo", type=Path)
    parser.add_argument("--player", type=int, default=1)
    parser.add_argument("--death", type=int, default=1)
    parser.add_argument("--width", type=int, choices=(1080, 1440), default=1080)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="deadeye-review-") as scratch:
        verify(parser.parse_args(), Path(scratch).resolve())
