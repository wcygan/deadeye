#!/usr/bin/env python3
"""Offline macOS replay soak. Use one complete demo with two rounds and map assets.

Default: 3 warmup + 12 measured cycles. For a longer run use --cycles 1200.
Compare medians of the first and last measured thirds, in the same process.
Fail on growth above 128 MiB RSS, 8 descriptors or 8 threads, or when cycle
p90 command latency exceeds both twice baseline and baseline plus 50 ms.
Whole cycles (including readiness waits, excluding resource probes) also fail
above both twice baseline and baseline plus 250 ms.
A missing acknowledgement (5 seconds), unusable view (20 seconds), incomplete
sample, crash or failed shutdown also fails the run. No private data is emitted.
"""
import argparse
import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

LIMITS = {"rss_mib": 128, "fds": 8, "threads": 8}
LATENCIES = {"p90_ms": 50, "cycle_ms": 250}


class SoakFailure(ValueError):
    """A fixed diagnostic safe to report outside the private library."""


def require(condition, reason):
    if not condition:
        raise SoakFailure(reason)


def assess(samples, cycles):
    require(cycles >= 9 and len(samples) == cycles, "Incomplete measured cycles")
    metrics = {}
    failures = []
    width = cycles // 3
    for name in (*LIMITS, *LATENCIES):
        values = [row.get(name) for row in samples]
        kinds = (int,) if name in ("fds", "threads") else (int, float)
        require(all(type(x) in kinds and math.isfinite(x) and x > 0 for x in values),
                f"Missing or invalid {name}")
        first = statistics.median(values[:width])
        last = statistics.median(values[-width:])
        if name in LATENCIES:
            limit = max(first * 2, first + LATENCIES[name])
        else:
            limit = first + LIMITS[name]
        metrics[name] = dict(first=first, last=last, peak=max(values), limit=limit)
        if last > limit:
            failures.append(name)
    return dict(cycles=cycles, metrics=metrics, failures=failures)


def resources(pid):
    def lines(*args):
        return subprocess.check_output([*args, str(pid)], stderr=subprocess.DEVNULL,
                                       timeout=5).splitlines()

    rss = int(lines("/bin/ps", "-o", "rss=", "-p")[0])
    # macOS ps -M prints one header, then one line per thread.
    threads = len(lines("/bin/ps", "-M", "-p")) - 1
    descriptors = lines("/usr/sbin/lsof", "-nP", "-Ff", "-p")
    fds = sum(line.startswith(b"f") and line[1:].isdigit() for line in descriptors)
    return dict(rss_mib=rss / 1024, threads=threads, fds=fds)


class Replay:
    def __init__(self, app, home):
        self.app = app
        self.dev = home / "dev"
        self.dev.mkdir(exist_ok=True)
        self.sequence = 0
        self.times = []

    def command(self, action, timeout=5, **params):
        self.sequence += 1
        start = time.monotonic()
        command = dict(id=self.sequence, action=action, **params)
        pending = self.dev / "pending.json"
        pending.write_text(json.dumps(command))
        pending.replace(self.dev / "cmd.json")
        while time.monotonic() - start < timeout:
            require(self.app.poll() is None or action == "quit", "App exited unexpectedly")
            try:
                reply = json.loads((self.dev / "ack.json").read_bytes())
            except FileNotFoundError:
                reply = {}
            if reply.get("id") == self.sequence:
                require(reply.get("ok") is True, f"{action} rejected")
                self.times.append((time.monotonic() - start) * 1000)
                return reply
            time.sleep(0.004)
        raise SoakFailure(f"{action} timed out")

    def ready(self, page):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            reply = self.command("state")
            state = reply["state"]
            if state["page"] == page and state["key"] and (page == "overview" or reply["view_ready"]):
                return state
        raise SoakFailure(f"{page} unavailable")

    def cycle(self, index, key):
        start_time = time.monotonic()
        self.times.clear()
        number = 1 + index % 2
        self.command("go", page="radar")
        self.ready("radar")
        start = self.command("seek", round=number, slot=number, camera="follow")["state"]
        require(start["round"] == number and start["player"] and start["key"] == key, "Seek failed")
        require(self.command("play")["state"]["running"], "Playback failed")
        time.sleep(0.25)
        end = self.command("pause")["state"]
        require(not end["running"] and end["tick"] > start["tick"], "Playback did not advance")
        self.command("go", page="world")
        world = self.ready("world")
        require(world["camera"] == "follow" and all(world[k] == end[k] for k in
                ("key", "player", "round", "tick")), "Follow lost review position")
        self.command("go", page="overview")
        require(self.ready("overview")["key"] == key, "Lost match")
        # Repeated fast acknowledgements can mask a slow scene transition.
        cycle_ms = (time.monotonic() - start_time) * 1000
        p90_ms = sorted(self.times)[math.ceil(.9 * len(self.times)) - 1]
        return dict(resources(self.app.pid), cycle_ms=cycle_ms, p90_ms=p90_ms)


def run(args, folder):
    exe = Path(os.environ.get("DEADEYE_EXE", Path(__file__).resolve().parents[1] / "deadeye"))
    home = folder / "home"
    env = dict(os.environ, DEADEYE_HOME=str(home))
    offline = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", exe.resolve()]
    io = dict(env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    require(subprocess.run(offline + ["--import", args.demo.resolve()], timeout=90, **io).returncode == 0,
            "Offline import failed")
    app = subprocess.Popen(offline + ["--dev", "--no-restore", "--page", "overview",
                                     "--width", "1080", "--height", "700"], **io)
    try:
        replay = Replay(app, home)
        replay.command("state", timeout=20)
        key = replay.ready("overview")["key"]
        samples = []
        for i in range(args.warmup + args.cycles):
            row = replay.cycle(i, key)
            if i >= args.warmup:
                samples.append(row)
        replay.command("quit")
        require(app.wait(timeout=15) == 0, "Failed shutdown")
        return assess(samples, args.cycles)
    finally:
        if app.poll() is None:
            app.terminate()
            try:
                app.wait(timeout=5)
            except subprocess.TimeoutExpired:
                app.kill()
                app.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("demo", type=Path)
    parser.add_argument("--warmup", type=int, default=3)
    parser.add_argument("--cycles", type=int, default=12)
    args = parser.parse_args()
    os.umask(0o077)
    try:
        require(sys.platform == "darwin" and args.demo.is_file(), "Supply a complete demo on macOS")
        require(args.warmup >= 1 and args.cycles >= 9, "Need at least one warmup and nine cycles")
        with tempfile.TemporaryDirectory(prefix="deadeye-soak-") as temp:
            result = run(args, Path(temp).resolve())
        print(json.dumps(result, allow_nan=False))
        return int(bool(result["failures"]))
    except (OSError, subprocess.SubprocessError, KeyError, IndexError, TypeError, AttributeError,
            OverflowError, ValueError) as error:
        print(json.dumps({"error": str(error) if isinstance(error, SoakFailure) else type(error).__name__}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
