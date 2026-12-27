#!/bin/bash
# Exercise real processes in a disposable library. No writes to the source demo.
set -euo pipefail
if [[ $# != 1 || ! -f "$1" || ! -r "$1" ]]; then
  echo "Usage: scripts/test-workers.sh /path/to/complete.dem" >&2
  exit 2
fi
source_file="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."
umask 077
scratch=$(mktemp -d "${TMPDIR:-/tmp}/deadeye-workers.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export DEADEYE_HOME="$scratch/library" TMPDIR="$scratch/"
export DEADEYE_TEST_WORKER_EXE="${DEADEYE_EXE:-$PWD/deadeye}"
[[ -x "$DEADEYE_TEST_WORKER_EXE" ]] || { echo "Build Deadeye first." >&2; exit 2; }
export DEADEYE_TEST_DEMO="$scratch/review.dem"
cp -c "$source_file" "$DEADEYE_TEST_DEMO" 2>/dev/null || cp "$source_file" "$DEADEYE_TEST_DEMO"
chmod 400 "$DEADEYE_TEST_DEMO"
BLOOD_NO_VERDICT_CACHE=1 blood test app/import_stress_tests.blood --timeout 60
python3 -B - <<'PY'
import hashlib, json, os, re, select, shutil, signal, sqlite3, subprocess, time
from pathlib import Path
from scripts import perf_gate

exe = Path(os.environ["DEADEYE_TEST_WORKER_EXE"]).resolve()
demo = Path(os.environ["DEADEYE_TEST_DEMO"])
scratch = demo.parent
library = Path(os.environ["DEADEYE_HOME"])
bad, short = scratch / "bad.dem", scratch / "short.dem"
bad.write_bytes(b"invalid!" * 1024)
with demo.open("rb") as f:
    short.write_bytes(f.read(4096))

# Schema setup can overlap the first parse only after the parent has
# established that this is an empty library. Reject these before dispatch.
for label, sql in (
        ("foreign", "CREATE TABLE unrelated(id INTEGER PRIMARY KEY)"),
        ("future", "PRAGMA application_id=0x44455945; PRAGMA user_version=500")):
    home = scratch / label
    home.mkdir()
    source = home / "library.sqlite3"
    db = sqlite3.connect(source)
    db.executescript(sql)
    db.close()
    original = source.read_bytes()
    result = subprocess.run([exe, "--import", demo, "--profile-json"], capture_output=True,
                            env=dict(os.environ, DEADEYE_HOME=str(home)), timeout=30)
    assert result.returncode == 2 and not result.stdout
    assert result.stderr.strip() == b"Could not open the import library."
    assert source.read_bytes() == original and not list((home / "cache").glob("*"))
    assert not list((home / "jobs").glob("*"))

def rejected(check, value):
    try:
        check(value)
    except perf_gate.GateFailure:
        return
    raise AssertionError("unexpected telemetry accepted")

def send(proc, path, job, **options):
    msg = dict(job=job, path=str(path), rebuild="", **options)
    print(json.dumps(msg), file=proc.stdin, flush=True)
    assert select.select([proc.stdout], [], [], 30)[0], "worker timed out"
    reply = json.loads(proc.stdout.readline())
    assert reply["pid"] == proc.pid and reply["complete"]
    return reply

# Parser failures are ordinary responses. The live child must handle the
# next valid request and a duplicate without reopening a schema or database.
worker_home = scratch / "worker"
worker_home.mkdir()
proc = subprocess.Popen([exe, "--ingest-worker", worker_home], text=True,
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
try:
    # Force a publication error without changing permissions or filling
    # the disk. The same worker must still be able to publish a new job.
    blocked = worker_home / "cache"
    blocked.write_bytes(b"occupied")
    assert not send(proc, demo, "blocked")["success"]
    assert blocked.read_bytes() == b"occupied"
    blocked.unlink()
    for i, broken in enumerate((bad, short)):
        assert not send(proc, broken, f"bad{i}")["success"]
        ok = send(proc, demo, "" if i == 0 else "reuse")
        assert ok["success"] and ok["cached"] == (i != 0)
        assert re.fullmatch("[0-9a-f]{48}", ok["key"])
        for field in ("heap_allocs", "heap_bytes"):
            total = ok["profile"]["segment_" + field]
            assert total == sum(span[field] for span in ok["worker_spans"])
            assert (total == 0) == ok["cached"]
        if i == 0:
            key = ok["key"]
            assert ok["worker_spans"] and ok["profile"]["bh_parse_ns"]
        assert key == ok["key"]
        assert (worker_home / "cache" / (key + ".bhc")).is_file()
    # A changed file length invalidates the CLI's startup observation.
    # The child can still find and reuse the completed replay by full key.
    stale = send(proc, demo, "resized", absent_bytes=demo.stat().st_size + 1)
    assert stale["success"] and stale["cached"] and stale["key"] == key
    assert not stale["worker_spans"] and not stale["profile"]["bh_parse_ns"]
    profile = stale["profile"]
    assert profile["fingerprint_start_ns"] + profile["fingerprint_ns"] <= profile["unmap_start_ns"]
    assert profile["unmap_start_ns"] + profile["unmap_ns"] <= profile["decode_start_ns"]
    assert profile["decode_start_ns"] + profile["cache_restore_ns"] <= profile["summary_start_ns"]
    # Damage only the disposable cache. A bad tag rejects it before
    # decoding. A bad body must recover after the source was unmapped.
    replay = worker_home / "cache" / (key + ".bhc")
    reference = hashlib.sha256(replay.read_bytes()).digest()
    for job, offset in (("tag", replay.stat().st_size - 17), ("body", 16)):
        with replay.open("r+b") as f:
            f.seek(offset)
            damaged = f.read(1)[0] ^ 1
            f.seek(offset)
            f.write(bytes([damaged]))
        repaired = send(proc, demo, job)
        assert repaired["success"] and not repaired["cached"] and repaired["key"] == key
        assert repaired["worker_spans"] and repaired["profile"]["bh_parse_ns"]
        receipt = json.loads((worker_home / "jobs" / (job + ".json")).read_text())
        assert set(receipt) == {"path", "pid", "key", "message", "progress", "complete", "success", "cached", "rounds"}
        assert all(value == repaired[k] for k, value in receipt.items())
        assert hashlib.sha256(replay.read_bytes()).digest() == reference
        assert send(proc, demo, "reuse-" + job)["cached"]
    assert not (worker_home / "library.sqlite3").exists()
    proc.stdin.close()
    assert proc.wait(timeout=10) == 0
finally:
    if proc.poll() is None:
        proc.kill()
        proc.wait()

# Only signal a child of this invocation, identified via an active job in
# the fresh library. Never use a global process-name match.
def batch(path, interrupt=None, root=library):
    proc = subprocess.Popen([exe, "--import", path, "--profile-json",
                             "--trace", scratch / "batch.trace"], text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env=dict(os.environ, DEADEYE_HOME=str(root), DEADEYE_WORKERS="1"))
    try:
        if interrupt:
            deadline = time.monotonic() + 15
            while proc.poll() is None and time.monotonic() < deadline:
                jobs = list((root / "jobs").glob("*.json"))
                if jobs:
                    try:
                        active = json.loads(jobs[0].read_text())
                    except FileNotFoundError:
                        continue
                    assert not active["complete"] and active["path"] == str(path)
                    pid = active["pid"]
                    assert pid > 1
                    ppid = subprocess.check_output(["ps", "-p", str(pid), "-o", "ppid="])
                    assert int(ppid) == proc.pid
                    if interrupt == "writing":
                        # The key and PID are known from the first run.
                        # Observe this child's actual unpublished file.
                        leaf = f".{key}.bhc.blood-tmp-{pid}-*"
                        while proc.poll() is None and time.monotonic() < deadline:
                            if any((root / "cache").glob(leaf)):
                                break
                            time.sleep(.0002)
                        else:
                            raise RuntimeError("Missed the cache write. Use a longer recording.")
                    os.kill(pid, signal.SIGKILL)
                    break
                time.sleep(.001)
            else:
                raise RuntimeError("Missed the active worker. Use a longer recording.")
        out, err = proc.communicate(timeout=60)
        assert proc.returncode == 0, "batch failed"
        assert not err.strip(), "unexpected diagnostic in profiling mode"
        report = perf_gate.decode(out)
        summary = report["import_summary"]
        assert summary["worker_restarts"] == int(bool(interrupt))
        assert summary["demo_count"] == 1
        if not summary["cached_count"]:
            phases = perf_gate.decode((scratch / "batch.trace").read_bytes())
            perf_gate.validate_trace(phases)
            perf_gate.validate_import_times(phases, summary)
            perf_gate.validate_storage(phases, report["sqlite"])
            size = path.stat().st_size
            perf_gate.validate_catalog(root, summary, {path: size})
            rejected(lambda files: perf_gate.validate_catalog(root, summary, files), {short: size})
            rejected(lambda rec: perf_gate.validate_catalog(root, rec, {path: size}),
                     dict(summary, total_bhc_bytes=summary["total_bhc_bytes"] + 1))
            for metric in ("wall_throughput_gb_s", "per_demo_import_gb_s", "bh_parse_gb_s",
                           "import_wrapper_tax", "bhc_amplification"):
                rejected(lambda rec: perf_gate.validate_import_times(phases, rec), dict(summary, **{metric: 0}))
            events = phases["traceEvents"]
            check = lambda t: perf_gate.validate_import_times(t, summary)
            rejected(lambda t: perf_gate.validate_import_times(t, dict(
                summary, max_worker_count=summary["max_worker_count"] + 1)), phases)
            worker = next(e for e in events if e["name"] == "bh_worker_seg" and e["dur"])
            rejected(check, dict(phases, traceEvents=events + [worker]))
            # A valid name alone cannot prove the claimed ordering.
            for name, field, wrong in (("worker_request", "dur", 1), ("catalog_update", "ts", 0),
                                       ("bh_stats", "tid", 1), ("unmap", "ts", 0),
                                       ("bhc_write", "ts", 0), ("match_summary", "dur", 1),
                                       ("bh_keyframe_scan", "ts", 0), ("bh_worker_seg", "ts", 0),
                                       ("bh_worker_seg", "tid", 1500)):
                event = next(e for e in events if e["name"] == name)
                original_value = event[field]
                event[field] = wrong
                rejected(check, phases)
                event[field] = original_value
            read = next(e for e in events if e["name"] == "catalog_load")
            read["ts"] = 0
            rejected(lambda t: perf_gate.validate_storage(t, report["sqlite"]), phases)
        return summary
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()

interrupted = scratch / "interrupted"
assert batch(demo, "writing", interrupted)["cached_count"] == 0
assert not list((interrupted / "jobs").iterdir())
assert list((interrupted / "cache").iterdir()) == [interrupted / "cache" / (key + ".bhc")]
assert batch(demo, "active")["cached_count"] == 0
cache = library / "cache" / (key + ".bhc")
original = cache.stat()
moved = scratch / "relocated.dem"
demo.rename(moved)
assert batch(moved)["cached_count"] == 1
assert (cache.stat().st_ino, cache.stat().st_mtime_ns) == (original.st_ino, original.st_mtime_ns)
with sqlite3.connect(str(library / "library.sqlite3")) as db:
    db.execute("pragma query_only=on")
    assert db.execute("pragma integrity_check").fetchall() == [("ok",)]
    assert db.execute("select digest,path from matches").fetchall() == [(key, str(moved))]
assert not list((library / "jobs").iterdir())
assert not list((library / "cache").glob("*.blood-tmp-*"))
# A fresh directory containing two copies exercises scheduling before
# either path has been cataloged. Verify both reports and the final key.
copies = scratch / "copies"
copies.mkdir()
both = scratch / "simultaneous"
for name in ("first.dem", "second.dem"):
    shutil.copyfile(moved, copies / name)
# Hidden entries and directory aliases are skipped by the application too.
alias = copies / "alias"
alias.symlink_to(copies, target_is_directory=True)
(copies / ".hidden.dem").write_bytes(b"hidden")
assert perf_gate.corpus_files(copies) == {copies / name: moved.stat().st_size for name in ("first.dem", "second.dem")}
alias.unlink()
result = subprocess.run([exe, "--import", copies, "--profile-json",
                         "--trace", scratch / "both.trace"], capture_output=True, timeout=60,
                        env=dict(os.environ, DEADEYE_HOME=str(both), DEADEYE_WORKERS="4"))
assert result.returncode == 0 and not result.stderr.strip()
report = perf_gate.decode(result.stdout)
perf_gate.validate_profile(report)
trace = perf_gate.decode((scratch / "both.trace").read_bytes())
traced = perf_gate.validate_trace(trace)
summary = report["import_summary"]
perf_gate.validate_startup(trace, summary)
assert traced["bh_worker_seg"] == summary["worker_segment_count"] > 0
assert traced["zero_duration_segment_count"] == summary["zero_duration_segment_count"]
for name in ("heap_allocs", "heap_bytes"):
    assert summary["total_segment_" + name] == traced[name] > 0
assert summary["demo_count"] == 2 and summary["cached_count"] == 1
assert summary["total_bhc_bytes"] == original.st_size
assert list((both / "cache").glob("*.bhc")) == [both / "cache" / (key + ".bhc")]
with sqlite3.connect(str(both / "library.sqlite3")) as db:
    db.execute("pragma query_only=on")
    assert db.execute("pragma integrity_check").fetchall() == [("ok",)]
    assert db.execute("select digest,path from matches").fetchall() == [(key, str(copies / "second.dem"))]
assert not list((both / "jobs").iterdir())
# Exercise the gate with real producer output and plausible privacy leaks.
rejected(perf_gate.validate_profile, dict(report, path="private"))
rejected(perf_gate.validate_profile, dict(report, cpu_model="Apple M5 Max private"))
rejected(perf_gate.validate_profile, dict(report, cpu_cores=0))
rejected(perf_gate.validate_profile, dict(report, task_threads=0))
# Exact counts must survive reading the saved baseline back into u64 fields.
for invalid in (False, 0.0, -1, 1 << 64, 10**500):
    rejected(perf_gate.validate_profile, dict(report, frame_summary=dict(
        report["frame_summary"], playback_heap=dict(report["frame_summary"]["playback_heap"], samples=invalid))))
rejected(perf_gate.validate_profile, dict(report, peak_rss_bytes=76561197960265728))
rejected(perf_gate.validate_profile, dict(report, replay=dict(report["replay"], view="private")))
commit = next(e for e in trace["traceEvents"] if e["name"] == "sqlite_commit")
stamp = commit["ts"]
commit["ts"] = 0
rejected(lambda t: perf_gate.validate_startup(t, summary), trace)
commit["ts"] = stamp
segment = next(e for e in trace["traceEvents"] if e["name"] == "bh_worker_seg" and e["args"]["heap_allocs"])
events = trace["traceEvents"]
label = next(e for e in events if e["ph"] == "M" and e["tid"] == segment["tid"])
rejected(perf_gate.validate_trace, dict(trace, traceEvents=[e for e in events if e is not label]))
rejected(perf_gate.validate_trace, dict(trace, traceEvents=events + [label]))
label["args"]["name"] = "bloodhound.worker.900"
rejected(perf_gate.validate_trace, trace)
label["args"]["name"] = perf_gate.lane_label(segment["tid"])
fields = segment["args"]
duration = segment["dur"]
segment["dur"] = 0
rejected(perf_gate.validate_trace, trace)
segment["args"] = {"heap_allocs": 0, "heap_bytes": 0}
assert perf_gate.validate_trace(trace)["zero_duration_segment_count"] == summary["zero_duration_segment_count"] + 1
segment["dur"] = duration
for bad in (dict(fields, demo="private"), dict(fields, heap_bytes="private"),
            dict(fields, heap_allocs=1.5), dict(fields, heap_bytes=76561197960265728), {}):
    segment["args"] = bad
    rejected(perf_gate.validate_trace, trace)
segment["args"] = fields
trace["traceEvents"][0]["args"]["name"] = "private"
rejected(perf_gate.validate_trace, trace)
rejected(perf_gate.decode, b'{"mode":"import","mode":"pace"}')
for flag in ("--profile-json", "--trace", "--compare-baseline"):
    r = subprocess.run([exe, "--camera", "private-canary", flag], capture_output=True, timeout=10)
    assert r.returncode == 2 and b"private-canary" not in r.stdout + r.stderr
protected = scratch / "baseline.json"
protected.write_bytes(result.stdout)
r = subprocess.run([exe, "--import", moved, "--trace", protected], capture_output=True, timeout=60)
assert r.returncode == 8 and protected.read_bytes() == result.stdout
assert str(scratch).encode() not in r.stderr + r.stdout
print("Passed failed writes, corrupt and truncated inputs, child reuse, active and mid-write SIGKILL retries, duplicates, relocation, SQLite and telemetry checks.")
PY
