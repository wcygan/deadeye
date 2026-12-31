"""Measure the same local workload once for warmup and three times for comparison."""
import argparse
from bisect import bisect_right
import collections
from contextlib import closing
import json
import math
import os
from pathlib import Path
import re
try:
    import resource
except ImportError:  # pragma: no cover - non-POSIX fallback
    resource = None
import sqlite3
import stat
import statistics
import subprocess
import sys
import tempfile
import time


class GateFailure(Exception):
    """Only fixed labels and numbers may appear in gate diagnostics."""


def require(condition, message="unexpected or private telemetry field"):
    if not condition:
        raise GateFailure(message)


def unique_keys(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON key")
    return result


def decode(raw):
    return json.loads(raw, object_pairs_hook=unique_keys)


def fields(obj, names):
    require(isinstance(obj, dict) and obj.keys() == set(names.split()))


# Only durations in microseconds and derived import ratios use JSON floats.
# An integer-valued float can compare equal to the original counter in Python
# while still making a saved baseline unreadable by Blood's integer decoder.
FLOAT_FIELDS = set("""
ts dur wall_throughput_gb_s per_demo_import_gb_s bh_parse_gb_s
import_wrapper_tax bhc_amplification straggler_ratio_max""".split())


def numeric(obj, names):
    for key in names.split():
        value = obj[key]
        require(type(value) is int or (key in FLOAT_FIELDS and type(value) is float and math.isfinite(value)))
        if key == "tick_delta":
            require(-(1 << 31) <= value < (1 << 31))
        else:
            require(0 <= value < (1 << 64))
        require(not 76561197960265728 <= value < 76561202255233024)


def stats(obj, scalars, latencies):
    fields(obj, scalars + " " + latencies)
    numeric(obj, scalars)
    for name in latencies.split():
        v = obj[name]
        keys = "count p50_ns p95_ns p99_ns max_ns"
        fields(v, keys)
        numeric(v, keys)
        require(v["p50_ns"] <= v["p95_ns"] <= v["p99_ns"] <= v["max_ns"])


MAPS = set("de_ancient de_anubis de_cache de_dust2 de_inferno de_mirage de_nuke de_overpass "
           "de_train de_vertigo cs_office cs_italy".split()) | {""}
IMPORT_SCALARS = """
active_lanes max_child_threads total_child_cpu_ns
demo_count cached_count fallback_sequential_count sequential_scan_count round_retry_count total_discarded_parse_ns
wall_ns startup_ns library_open_ns entry_to_ready_ns total_input_bytes total_decompressed_bytes
total_bhc_bytes total_stage_bytes worker_restarts max_mapped_rss_bytes max_parse_peak_rss_bytes
max_parse_rss_bytes max_encode_peak_rss_bytes total_parse_allocs total_encode_allocs
worker_segment_count zero_duration_segment_count total_segment_heap_allocs total_segment_heap_bytes
max_child_peak_rss_bytes wall_throughput_gb_s per_demo_import_gb_s bh_parse_gb_s import_wrapper_tax
bhc_amplification straggler_ratio_max schema_cache_hits schema_cache_misses max_worker_count
total_entity_updates total_fast_skips_limit0 peak_scratch_bytes"""
IMPORT_TIMES = """
child_cpu_ns
schema_compile_ns cache_restore_ns total_import_ns child_spawn_ns mmap_ns unmap_ns match_summary_ns read_ahead_ns fingerprint_ns
bh_prep_ns bh_keyframe_scan_ns bh_parse_ns bh_merge_ns bh_stats_ns bh_l2_ns bhc_encode_ns bhc_write_ns
stage_write_ns duckdb_append_ns sqlite_commit_ns"""
FRAME_SCALARS = """
peak_vram_mib hiz_tested hiz_culled hiz_culled_pct seek_hitches frames_recorded dropped_frames
hitch_count first_frame_ns playback_ready_ns tick_advances excluded_seeks camera_subject_changes"""
PHASES = """
world_encode_ns scene_prepare_ns world_wait_ns gpu_device_ns ui_device_ns readback_device_ns after_readback_ns
fog_of_war_ns smoke_sim_ns frame_interval_ns
event_pump_ns tick_resolve_ns ui_layout_ns gpu_encode_ns gpu_complete_ns"""
FRAME_TIMES = PHASES + " wall_ns work_ns seek_submit_ns seek_complete_ns playback_submit_ns playback_complete_ns"
HITCH_SCALARS = PHASES + """
thread_cpu_ns heap_allocs heap_bytes vram_mib hiz_tested hiz_culled hiz_culled_pct dropped_frames tick_delta active_layers frame_ns rss_mib"""
HEAP = "samples allocating_samples total_allocs total_bytes max_allocs max_bytes"
SQL = "wal_bytes catalog_load_ns commit_count commit_p50_ns commit_p95_ns commit_max_ns busy_retries"
SQL_EXT = SQL + " busy_failures busy_retry_scope"
CPU_SERVICE_FIELDS = "scope cpu_clock wall_ns cpu_time_ns effective_cores matched_interval"
PROC_RES_FIELDS = ("scope wall_ns cpu_time_ns user_cpu_ns sys_cpu_ns minor_faults major_faults "
                   "inblock_ops oublock_ops voluntary_ctx_switches involuntary_ctx_switches max_rss_bytes valid_mask")
COUNTER_SCOPE_FIELDS = "counter unit scope available"
CONTENTION_CAVEAT = "wall_ns minus cpu_time_ns is not scheduler delay"
DE19_OPTIONAL_FIELDS = ("cpu_service", "process_resources", "counter_scopes", "missing_counters", "caveat")
BASE_PROFILE_FIELDS = ("schema_version bloodhound_rev mode cpu_model cpu_cores task_threads peak_rss_bytes "
                       "import_summary sqlite duckdb_queries frame_summary replay")


def validate_profile(report):
    # Closed schemas also reject a new free-form field with an innocuous-looking value.
    require(isinstance(report, dict), "unexpected or private telemetry field")
    allowed = set(BASE_PROFILE_FIELDS.split()) | set(DE19_OPTIONAL_FIELDS)
    require(set(BASE_PROFILE_FIELDS.split()) <= report.keys() <= allowed, "unexpected or private telemetry field")
    require(report["schema_version"] == 2 and re.fullmatch("[0-9a-f]{40}", report["bloodhound_rev"]))
    require(report["mode"] in ("import", "benchmark", "pace") and report["duckdb_queries"] == [])
    require(re.fullmatch(r"unknown|Apple M[1-9](?: Max| Pro| Ultra)?", report["cpu_model"]))
    numeric(report, "cpu_cores task_threads peak_rss_bytes")
    require(report["cpu_cores"] and report["task_threads"] and report["peak_rss_bytes"], "missing CPU or RSS measurement")
    w = report["replay"]
    require(isinstance(w, dict))
    # Old imports and offscreen profiles retain their original thresholds.
    keys = "view renderer camera quality width_px height_px recording_bytes samples layers xray hud during_import"
    fields(w, keys + (" target_period_ns" if "target_period_ns" in w else ""))
    period = w.get("target_period_ns", 0)
    require(type(period) is int and (4_000_000 <= period <= 20_000_000 if report["mode"] == "pace" else period == 0),
            "invalid or missing pacing period, record a matching baseline")
    numeric(w, "width_px height_px recording_bytes samples layers")
    require(w["view"] in ("", "world", "radar") and w["renderer"] in ("", "pack", "mesh", "radar"))
    require(w["camera"] in ("", "follow", "eyes", "free") and w["quality"] in ("", "low", "medium", "high", "ultra"))
    require(all(type(w[k]) is bool for k in ("xray", "hud", "during_import")))
    sq = report["sqlite"]
    require(isinstance(sq, dict), "unexpected or private telemetry field")
    if sq.keys() == set(SQL.split()):
        numeric(sq, SQL)
    else:
        fields(sq, SQL_EXT)
        numeric(sq, SQL + " busy_failures")
        require(sq["busy_retry_scope"] in ("observed_errors_only", "unavailable"), "invalid sqlite busy_retry_scope")
    if "cpu_service" in report:
        cs = report["cpu_service"]
        fields(cs, CPU_SERVICE_FIELDS)
        require(isinstance(cs["scope"], str) and isinstance(cs["cpu_clock"], str))
        numeric(cs, "wall_ns cpu_time_ns")
        require(type(cs["effective_cores"]) in (int, float) and math.isfinite(cs["effective_cores"]) and cs["effective_cores"] >= 0)
        require(type(cs["matched_interval"]) is bool)
    if "process_resources" in report:
        pr = report["process_resources"]
        fields(pr, PROC_RES_FIELDS)
        require(isinstance(pr["scope"], str))
        numeric(pr, " ".join(PROC_RES_FIELDS.split()[1:]))
    if "counter_scopes" in report:
        css = report["counter_scopes"]
        require(isinstance(css, list))
        for item in css:
            fields(item, COUNTER_SCOPE_FIELDS)
            require(isinstance(item["counter"], str) and re.fullmatch(r"[a-z0-9_]{1,64}", item["counter"]))
            require(isinstance(item["unit"], str) and re.fullmatch(r"[a-z0-9_/]{1,32}", item["unit"]))
            require(isinstance(item["scope"], str) and re.fullmatch(r"[a-z0-9_]{1,64}", item["scope"]))
            require(type(item["available"]) is bool)
    if "missing_counters" in report:
        mc = report["missing_counters"]
        require(isinstance(mc, list) and all(isinstance(k, str) and re.fullmatch(r"[a-z0-9_]{1,64}", k) for k in mc))
    if "caveat" in report:
        require(report["caveat"] == CONTENTION_CAVEAT, "unexpected contention caveat")
    stats(report["import_summary"], IMPORT_SCALARS, IMPORT_TIMES)
    a = report["import_summary"]
    scans, retries = a["sequential_scan_count"], a["round_retry_count"]
    require(max(scans, retries) <= a["fallback_sequential_count"] <= min(scans + retries, a["demo_count"]) and
            bool(a["total_discarded_parse_ns"]) == bool(retries), "inconsistent sequential fallback counts")
    frames = report["frame_summary"].copy()
    hitches = frames.pop("hitches")
    for name in ("seek_heap", "playback_heap"):
        heap = frames.pop(name, None)
        fields(heap, HEAP)
        numeric(heap, HEAP)
        require(heap["allocating_samples"] <= min(heap["samples"], heap["total_allocs"]) and
                heap["max_allocs"] <= heap["total_allocs"] and heap["max_bytes"] <= heap["total_bytes"],
                "invalid frame allocation totals")
    stats(frames, FRAME_SCALARS, FRAME_TIMES)
    require(frames["hiz_culled"] <= frames["hiz_tested"] and frames["hiz_culled_pct"] <= 100)
    require(isinstance(hitches, list) and len(hitches) <= 32)
    for h in hitches:
        fields(h, HITCH_SCALARS + " map_name view_mode is_seek")
        numeric(h, HITCH_SCALARS)
        require(h["map_name"] in MAPS and h["view_mode"] in ("radar_2d", "world_3d", "other"))
        require(type(h["is_seek"]) is bool)


CATEGORIES = {
    "host": "worker_request child_spawn mmap unmap match_summary fingerprint review_load review_index "
            "map_validate radar_load spatial_load",
    "storage": "library_open catalog_update read_ahead cache_restore bhc_write stage_write duckdb_append sqlite_commit "
               "catalog_load bhc_verify",
    "bloodhound": "bh_discarded_parse bh_prep bh_keyframe_scan bh_parse bh_merge bh_stats bhc_encode bhc_decode",
    "bloodhound.worker": "bh_worker_seg",
    "playback": "frame seek tick_resolve first_frame",
    "ui": "event_pump ui_layout scene_prepare window_open artwork_upload review_install logo_load badges_load banners_load",
    "gpu": "world_encode world_wait gpu_encode gpu_complete world_device ui_device readback_device world_prepare",
}
LANES = {0: "bloodhound", 2: "deadeye.storage", 200: "deadeye.frame", 201: "deadeye.seek",
         202: "deadeye.gpu", 203: "deadeye.composite", 210: "deadeye.startup", 211: "deadeye.review",
         212: "deadeye.radar", 213: "deadeye.spatial", 214: "deadeye.logo",
         215: "deadeye.badges", 216: "deadeye.banners"}
MAX_IMPORT_LANES = 6
for i in range(MAX_IMPORT_LANES):
    host_tid = (1 + 2 * i) if i < 4 else (40 + i)
    LANES[host_tid] = "deadeye.import.host" + (f".{i}" if i else "")
    LANES[10 + i] = f"deadeye.hash.{i}"
    LANES[20 + i] = f"deadeye.io.{i}"
    LANES[30 + i] = f"deadeye.summary.{i}"

HOST_TIDS = {(1 + 2 * i) if i < 4 else (40 + i): i for i in range(MAX_IMPORT_LANES)}


def lane_label(tid):
    if tid in LANES:
        return LANES[tid]
    lane, worker = divmod(tid - 1000, 1024)
    require(0 <= lane < MAX_IMPORT_LANES, "unknown trace lane")
    return "bloodhound" + (f".{lane}" if lane else "") + f".worker.{worker}"


FRAME_OPTIONAL_COUNTERS = (
    "thread_cpu_ns",
    "fog_of_war_ns",
    "smoke_sim_ns",
    "rss_mib",
    "vram_mib",
    "hiz_tested",
    "hiz_culled",
    "dropped_frames",
)
FRAME_ARG_KEYS = ("heap_allocs", "heap_bytes") + FRAME_OPTIONAL_COUNTERS
FRAME_ARG_KEY_SET = set(FRAME_ARG_KEYS)


def validate_trace(trace):
    fields(trace, "traceEvents displayTimeUnit")
    require(trace["displayTimeUnit"] == "ms" and isinstance(trace["traceEvents"], list))
    counts = collections.Counter()
    declared, used = set(), {0}
    for e in trace["traceEvents"]:
        numeric(e, "pid tid")
        tid = e["tid"]
        require(e["pid"] == 1 and type(tid) is int)
        if e["ph"] == "M":
            fields(e, "name ph pid tid args")
            fields(e["args"], "name")
            require(tid not in declared and e["name"] == ("thread_name" if tid else "process_name") and
                    e["args"]["name"] == lane_label(tid), "inconsistent trace lane metadata")
            declared.add(tid)
        else:
            used.add(tid)
            keys = "name cat ph pid tid ts dur"
            if e.get("name") == "bh_worker_seg":
                keys += " args"
                fields(e, keys)
                fields(e["args"], "heap_allocs heap_bytes")
                numeric(e["args"], "heap_allocs heap_bytes")
                for name, value in e["args"].items():
                    counts[name] += value
            elif e.get("name") in ("frame", "seek"):
                keys += " args"
                fields(e, keys)
                args = e["args"]
                require(isinstance(args, dict))
                arg_keys = set(args.keys())
                require("heap_allocs" in arg_keys and "heap_bytes" in arg_keys,
                        "missing heap args on frame event")
                require(arg_keys <= FRAME_ARG_KEY_SET, "unknown trace counter key")
                require(all(not _PRIVATE_KEY_RE.search(k) for k in arg_keys),
                        "private identifier key in trace args")
                numeric(args, " ".join(args.keys()))
                if "hiz_culled" in args:
                    require(args["hiz_culled"] <= args.get("hiz_tested", 0),
                            "inconsistent Hi-Z counter in trace")
            else:
                fields(e, keys)
            numeric(e, "ts dur")
            require(tid > 0 and e["ph"] == "X" and e["name"] in CATEGORIES.get(e["cat"], "").split())
            if e["dur"] == 0:
                # An empty range may finish within a single clock tick.
                require(e["name"] == "bh_worker_seg" and not any(e["args"].values()),
                        "zero duration on a nonempty span")
                counts["zero_duration_segment_count"] += 1
            counts[e["name"]] += 1
    require(used <= declared, "missing trace lane metadata")
    return counts


def check_distribution(durations, stats_ns):
    durations.sort()
    n = len(durations)
    require(n == stats_ns["count"] > 0 and stats_ns["max_ns"] == durations[-1] and
            all(stats_ns[f"p{q}_ns"] == durations[(q * n - 1) // 100] for q in (50, 95, 99)),
            "trace timings disagree with profile")


def validate_startup(trace, summary):
    """On an empty library the first parse can overlap schema creation."""
    events = [e for e in trace["traceEvents"] if e["ph"] == "X"]
    openings = [e for e in events if e["name"] == "library_open"]
    require(len(openings) == 1, "missing library open trace")
    opening = openings[0]
    start = round(opening["ts"] * 1000)
    duration = round(opening["dur"] * 1000)
    queued, ready = summary["startup_ns"], summary["entry_to_ready_ns"]
    require(ready == queued + summary["wall_ns"] and 0 <= start <= queued and
            duration == summary["library_open_ns"] > 0 and start + duration <= ready,
            "inconsistent library startup times")
    for e in events:
        if e["name"] in ("worker_request", "child_spawn", "mmap", "sqlite_commit", "catalog_update"):
            earliest = start + duration if e["name"] in ("sqlite_commit", "catalog_update") else queued
            require(earliest <= round(e["ts"] * 1000) and round((e["ts"] + e["dur"]) * 1000) <= ready,
                    "work outside the import window or write before library setup")


def validate_workers(trace, parses, summary):
    """Bloodhound assigns dense worker IDs independently within each parse."""
    starts, ends = collections.defaultdict(list), collections.defaultdict(list)
    ids = {}
    for p in parses:
        lane = HOST_TIDS.get(p["tid"])
        require(lane is not None, "unknown parse host lane")
        start = round(1000 * p["ts"])
        require(not ends[lane] or ends[lane][-1] <= start, "overlapping parses in one child")
        ids[lane, len(starts[lane])] = set()
        starts[lane].append(start)
        ends[lane].append(start + round(1000 * p["dur"]))

    segments = [(e["tid"], round(1000 * e["ts"]), round(1000 * e["dur"]))
                for e in trace["traceEvents"] if e["name"] == "bh_worker_seg"]
    last_end = {}
    for tid, start, duration in sorted(segments):
        lane, worker = divmod(tid - 1000, 1024)
        index = bisect_right(starts[lane], start) - 1
        require(index >= 0 and start + duration <= ends[lane][index], "worker segment outside parse")
        require(last_end.get(tid, 0) <= start, "overlapping segments on one worker")
        last_end[tid] = start + duration
        ids[lane, index].add(worker)
    require(all(group and max(group) + 1 == len(group) for group in ids.values()),
            "missing worker lanes within parse")
    require(max(map(len, ids.values())) == summary["max_worker_count"] <= summary["max_child_threads"],
            "worker lanes disagree with profile or thread budget")


def validate_requests(trace, summary, spans):
    """Match the host round trip and its share of the actual catalog update."""
    # Export groups receipts by drain, with one update first. The next
    # request on a worker may already be running when its receipt is stored.
    publish, last, rows = None, {}, 0
    elapsed = []
    for event in trace["traceEvents"]:
        if event["name"] == "catalog_update":
            require(publish is None or rows, "empty catalog update")
            publish, rows = event, 0
        elif event["name"] == "worker_request":
            lane = event["tid"]
            start = round(event["ts"] * 1000)
            duration = round(event["dur"] * 1000)
            require(publish and last.get(lane, 0) <= start and
                    start + duration <= round(publish["ts"] * 1000), "inconsistent request timing")
            last[lane] = start + duration
            elapsed.append(duration + round(publish["dur"] * 1000))
            rows += 1
    require(rows and len(elapsed) == summary["demo_count"], "missing worker round trips")
    check_distribution(elapsed, summary["total_import_ns"])

    size = summary["total_input_bytes"]
    phases = {k: sum(round(e["dur"] * 1000) for e in spans[k])
              for k in ("bh_prep", "bh_parse", "bh_merge", "bh_stats")}
    require(size > 0 and summary["wall_ns"] > 0 and phases["bh_parse"] > 0, "empty workload")
    for key, expected in (
        ("wall_throughput_gb_s", size / summary["wall_ns"]),
        ("per_demo_import_gb_s", size / sum(elapsed)),
        ("bh_parse_gb_s", size / sum(phases.values())),
        ("bhc_amplification", summary["total_bhc_bytes"] / size),
        ("import_wrapper_tax", sum(elapsed) / phases["bh_parse"]),
    ):
        require(math.isclose(summary[key], expected, rel_tol=1e-12), "import rates disagree with trace")


def validate_import_times(trace, summary):
    """Match each fresh import to its worker, including overlapping operations."""
    phases = ("mmap fingerprint bh_prep bh_keyframe_scan bh_parse bh_merge unmap "
              "match_summary bh_stats bhc_encode bhc_write").split()
    spans = {name: [] for name in phases}
    for event in trace["traceEvents"]:
        if event["ph"] == "X" and event["name"] in spans:
            spans[event["name"]].append(event)
    # Each worker handles one request at a time. Order by worker, then by
    # start within that worker, independent of how the parent drained them.
    for name, events in spans.items():
        events.sort(key=lambda e: (e["tid"], e["ts"]))
        require(len(events) == summary["demo_count"], "incomplete import trace")
        check_distribution([round(e["dur"] * 1000) for e in events], summary[name + "_ns"])

    def end(event):
        return event["ts"] + event["dur"]

    for mapping, fingerprint, prep, scan, parse, merge, unmap, catalog, stats, encode, write in zip(*spans.values()):
        # Lane numbering mirrors encode_chrome_trace in app/telemetry.blood.
        host = mapping["tid"]
        worker = HOST_TIDS.get(host)
        require(worker is not None and host == prep["tid"] == scan["tid"] == parse["tid"] == merge["tid"] == unmap["tid"] ==
                encode["tid"] and fingerprint["tid"] == 10 + worker and write["tid"] == 20 + worker and
                catalog["tid"] == stats["tid"] == 30 + worker, "wrong import lane")
        require(end(mapping) <= min(fingerprint["ts"], prep["ts"]) + 0.001 and
                prep["ts"] <= scan["ts"] and end(scan) <= end(prep) + 0.001 and
                end(prep) <= parse["ts"] + 0.001 and end(parse) <= merge["ts"] + 0.001 and
                max(end(fingerprint), end(merge)) <= unmap["ts"] + 0.001 and
                end(unmap) <= min(catalog["ts"], encode["ts"]) + 0.001 and
                catalog["ts"] <= stats["ts"] and end(stats) <= end(catalog) + 0.001 and
                max(end(catalog), end(encode)) <= write["ts"] + 0.001, "inconsistent import ordering")
    requests = sorted((e for e in trace["traceEvents"] if e["name"] == "worker_request"),
                      key=lambda e: (e["tid"], e["ts"]))
    validate_requests(trace, summary, spans)
    for request, mapping, write in zip(requests, spans["mmap"], spans["bhc_write"]):
        require(request["tid"] == mapping["tid"] and request["ts"] <= mapping["ts"] and
                end(write) <= end(request) + 0.001, "import work outside its worker request")
    validate_workers(trace, spans["bh_parse"], summary)


def validate_storage(trace, sql):
    """One catalog read is nested in each transaction, even for a multi-receipt drain."""
    def spans(name):
        events = [e for e in trace["traceEvents"] if e["name"] == name]
        require(all(e["tid"] == 2 for e in events), "wrong storage lane")
        return sorted((round(e["ts"] * 1000), round(e["dur"] * 1000)) for e in events)

    updates, commits, reads = spans("catalog_update"), spans("sqlite_commit"), spans("catalog_load")
    count = len(commits)
    require(sql["commit_count"] == len(updates) == len(reads) == count > 0, "inconsistent transaction counts")
    exclusive, last = [], 0
    for (begin, total), (start, duration), (read, elapsed) in zip(updates, commits, reads):
        require(last <= begin == start <= read and read + elapsed <= start + duration <= begin + total,
                "inconsistent transaction timing")
        exclusive.append(duration - elapsed)
        last = begin + total
    exclusive.sort()
    require(sql["commit_p50_ns"] == exclusive[(count - 1) // 2] and
            sql["commit_p95_ns"] == exclusive[(95 * count - 1) // 100] and
            sql["commit_max_ns"] == exclusive[-1] and sql["catalog_load_ns"] == reads[-1][1],
            "transaction trace disagrees with profile")


def frame_heap(events):
    allocs = [e["args"]["heap_allocs"] for e in events]
    sizes = [e["args"]["heap_bytes"] for e in events]
    return dict(samples=len(events), allocating_samples=sum(n > 0 for n in allocs),
                total_allocs=sum(allocs), total_bytes=sum(sizes),
                max_allocs=max(allocs, default=0), max_bytes=max(sizes, default=0))


def validate_frame_times(spans, summary, target_period_ns):
    """Rebuild the distributions and hitch history from CPU timestamps."""
    def ns(us):
        return round(us * 1000)

    playback, seeks = spans["frame"], spans["seek"]
    require(summary["playback_heap"] == frame_heap(playback) and summary["seek_heap"] == frame_heap(seeks),
            "frame allocations disagree with trace")
    check_distribution([ns(e["dur"]) for e in playback], summary["wall_ns"])
    work_samples = [e["args"]["thread_cpu_ns"] for e in playback if e["args"].get("thread_cpu_ns", 0) > 0]
    check_distribution(work_samples, summary["work_ns"])
    for key in ("fog_of_war_ns", "smoke_sim_ns"):
        require(all(key in e["args"] for e in playback), f"missing {key} counter in trace")
        check_distribution([e["args"][key] for e in playback], summary[key])
    require(all("dropped_frames" in e["args"] for e in playback), "missing dropped_frames counter in trace")
    require(sum(e["args"]["dropped_frames"] for e in playback) == summary["dropped_frames"],
            "dropped frames disagree with trace")
    require(max((e["args"].get("vram_mib", 0) for e in playback), default=0) == summary["peak_vram_mib"],
            "peak VRAM disagrees with trace")
    hiz_tested = sum(e["args"].get("hiz_tested", 0) for e in playback)
    hiz_culled = sum(e["args"].get("hiz_culled", 0) for e in playback)
    require(hiz_tested == summary["hiz_tested"] and hiz_culled == summary["hiz_culled"],
            "Hi-Z culling totals disagree with trace")
    expected_pct = (100 * hiz_culled // hiz_tested) if hiz_tested else 0
    require(expected_pct == summary["hiz_culled_pct"], "Hi-Z culling percentage disagrees with trace")
    # The first paced interval begins after loading and audio setup. The
    # headless playback pass starts a new clock after its independent seeks.
    last = summary["playback_ready_ns"] if target_period_ns else 0
    limit = target_period_ns + target_period_ns // 2 if target_period_ns else 16_600_000
    intervals, hitches = [], []
    for e in seeks:
        duration = ns(e["dur"])
        if duration > 10_000_000:
            hitches.append((e, duration))
    require(len(hitches) == summary["seek_hitches"], "seek hitch count disagrees with trace")
    for e in playback:
        start, duration = ns(e["ts"]), ns(e["dur"])
        end = start + duration
        elapsed = end - last if last else duration
        if last:
            require(elapsed >= duration, "overlapping frames")
            intervals.append(elapsed)
        last = end
        if elapsed > limit:
            hitches.append((e, elapsed))
    check_distribution(intervals, summary["frame_interval_ns"])
    require(len(hitches) == summary["hitch_count"] and len(summary["hitches"]) == min(len(hitches), 32),
            "hitch count disagrees with trace")
    snapshots = {}
    for (event, duration), hitch in zip(hitches[-32:], summary["hitches"]):
        require((event["name"] == "seek") == hitch["is_seek"] and duration == hitch["frame_ns"],
                "hitch history disagrees with trace")
        require(all(hitch[key] == event["args"].get(key, 0) for key in FRAME_ARG_KEYS),
                "hitch counters disagree with trace")
        snapshots[event["ts"]] = hitch

    # A zero-length phase is omitted from Perfetto. All other CPU spans
    # partition the frame, including the final readback on a benchmark.
    phases = "event_pump tick_resolve world_encode scene_prepare world_wait ui_layout gpu_encode gpu_complete".split()
    require(all(e["tid"] in (200, 201) for key in phases for e in spans[key]), "unexpected CPU lane")
    for events, lane, phase in ((seeks, 201, "seek"), (playback, 200, "playback")):
        children = sorted((e for key in phases for e in spans[key] if e["tid"] == lane), key=lambda e: e["ts"])
        index = 0
        submitted, completed = [], []
        timings = {k: [] for k in phases}
        for frame in events:
            start, total = ns(frame["ts"]), ns(frame["dur"])
            at = start
            for key in phases:
                child = children[index] if index < len(children) else None
                duration = 0
                if child and child["name"] == key and ns(child["ts"]) == at:
                    duration = ns(child["dur"])
                    at += duration
                    index += 1
                timings[key].append(duration)
                if frame["ts"] in snapshots:
                    require(snapshots[frame["ts"]][key + "_ns"] == duration, "incorrect CPU attribution on hitch")
            require(frame["tid"] == lane and at == start + total, "frame phases disagree with trace")
            submitted.append(total - timings["gpu_complete"][-1])
            completed.append(total)
        require(index == len(children), "unexpected CPU phase")
        if events and not target_period_ns:
            check_distribution(submitted, summary[phase + "_submit_ns"])
            check_distribution(completed, summary[phase + "_complete_ns"])
        if lane == 200:
            for key in phases:
                check_distribution(timings[key], summary[key + "_ns"])
    return snapshots


def validate_replay_open(spans, summary, offline, world):
    """A review can load in parallel with the window. Both precede the first image."""
    def interval(name, lane):
        events = spans[name]
        require(len(events) == 1 and events[0]["tid"] == lane, f"missing or misplaced {name}")
        start = round(events[0]["ts"] * 1000)
        return start, start + round(events[0]["dur"] * 1000)

    start, first = interval("first_frame", 210)
    require(start == 0 and first == summary["first_frame_ns"] > 0, "invalid first frame time")
    ready = summary["playback_ready_ns"]
    require((ready == 0 if offline else ready >= first) and
            all(round(e["ts"] * 1000) >= max(first, ready) for e in spans["seek"] + spans["frame"]),
            "measurement started before the review was ready")
    _, catalog = interval("library_open", 2)
    window, opened = interval("window_open", 210)
    art, images = interval("artwork_upload", 210)
    for name, lane in (("logo_load", 214), ("badges_load", 215), ("banners_load", 216)):
        begin, end = interval(name, lane)
        require(catalog <= begin <= end <= art, "assets uploaded before preparation")
    install, installed = interval("review_install", 210)
    require(catalog <= window <= opened <= art <= images <= install <= installed <= first,
            "invalid window startup sequence")
    if world:
        prepare, prepared = interval("world_prepare", 210)
        require(installed <= prepare <= prepared <= first, "world prepared outside startup")
    else:
        require(not spans["world_prepare"], "unexpected 3D preparation")
    load, loaded = interval("review_load", 211)
    verify, verified = interval("bhc_verify", 211)
    decode, decoded = interval("bhc_decode", 211)
    index, indexed = interval("review_index", 211)
    check, checked = interval("map_validate", 211)
    require(catalog <= load <= verify <= verified == decode <= decoded <= index <= indexed <= check <= checked <= loaded <= install,
            "invalid cache, index or map validation sequence")
    for name, lane in (("radar_load", 212), ("spatial_load", 213)):
        begin, end = interval(name, lane)
        require(load <= begin <= end <= check, "assets validated before loading")


def validate_replay_times(trace, summary, target_period_ns, world):
    """Match each completed Metal command to its enclosing CPU interval."""
    offline = target_period_ns == 0
    spans = collections.defaultdict(list)
    for e in trace["traceEvents"]:
        if e["ph"] == "X":
            spans[e["name"]].append(e)
    for events in spans.values():
        events.sort(key=lambda e: e["ts"])
    validate_replay_open(spans, summary, offline, world)
    snapshots = validate_frame_times(spans, summary, target_period_ns)
    frames = sorted(spans["frame"] + spans["seek"], key=lambda e: e["ts"])
    for name, field, first, last, expected in (
        # Tracked render targets let the UI begin work before the world
        # finishes. The offscreen submission still waits for the composite.
        ("world_device", "gpu_device_ns", "world_encode", "gpu_encode" if offline else "world_wait", world),
        ("ui_device", "ui_device_ns", "gpu_encode", "gpu_encode", offline),
        # The blit is queued after the UI composite. It can begin before
        # the CPU returns from presenting the offscreen window.
        ("readback_device", "readback_device_ns", "gpu_encode", "gpu_complete", offline),
    ):
        stats_ns = summary[field]
        if not expected:
            require(not spans[name] and not stats_ns["count"] and all(not h[field] for h in snapshots.values()),
                    "unexpected device timing")
            continue
        require(len(spans[name]) == len(spans[first]) == len(spans[last]) == len(frames) > 0,
                "incomplete device timing")
        lane = 202 if name == "world_device" else 203
        durations = []
        for frame, start, end, device in zip(frames, spans[first], spans[last], spans[name]):
            require(device["tid"] == lane and start["tid"] == end["tid"] == frame["tid"] and
                    frame["ts"] <= start["ts"] <= device["ts"] and
                    device["ts"] + device["dur"] <= end["ts"] + end["dur"] + 0.001 and
                    end["ts"] + end["dur"] <= frame["ts"] + frame["dur"] + 0.001,
                    "device timing outside frame or CPU interval")
            duration = round(device["dur"] * 1000)
            if frame["ts"] in snapshots:
                require(snapshots[frame["ts"]][field] == duration, "incorrect device attribution on hitch")
            if frame["name"] == "frame":
                durations.append(duration)
        # The frame distribution excludes seeks, which have their own trace.
        check_distribution(durations, stats_ns)

    for scene, ui in zip(spans["world_device"], spans["ui_device"]):
        require(scene["ts"] <= ui["ts"] and scene["ts"] + scene["dur"] <= ui["ts"] + ui["dur"] + 0.001,
                "composite preceded the scene")
    for ui, transfer in zip(spans["ui_device"], spans["readback_device"]):
        require(ui["ts"] + ui["dur"] <= transfer["ts"] + 0.001, "readback preceded the composite")

    # A transfer can finish before the host returns from offscreen presentation.
    # The interval starts at the GPU timestamp, even for a very short read_frame call.
    if offline:
        remaining = []
        for frame, transfer in zip(frames, spans["readback_device"]):
            elapsed = round(1000 * (frame["ts"] + frame["dur"] - transfer["ts"] - transfer["dur"]))
            if frame["ts"] in snapshots:
                require(snapshots[frame["ts"]]["after_readback_ns"] == elapsed, "incorrect host delay on hitch")
            if frame["name"] == "frame":
                remaining.append(elapsed)
        check_distribution(remaining, summary["after_readback_ns"])
    else:
        require(not summary["after_readback_ns"]["count"] and all(not h["after_readback_ns"] for h in snapshots.values()),
                "unexpected live readback timing")


def replay_samples(mode, soak):
    if soak:
        return 600
    return 120 if mode == "pace" else 60


def corpus_files(folder):
    """Independent inventory. Keep paths in memory and out of reports."""
    files, pending = {}, [folder]
    while pending:
        for path in pending.pop().iterdir():
            if path.name.startswith("."):
                continue
            info = path.lstat()
            if getattr(info, "st_flags", 0) & stat.UF_HIDDEN:
                continue
            if stat.S_ISDIR(info.st_mode):
                pending.append(path)
            elif stat.S_ISREG(info.st_mode) and path.suffix.lower() == ".dem":
                files[path.absolute()] = info.st_size
    require(files, "empty corpus")
    return files


def validate_catalog(home, summary, inputs):
    # Recreate WAL sidecars if necessary, but never create a missing catalog
    # or write SQL changes during verification.
    db = sqlite3.connect((home / "library.sqlite3").as_uri() + "?mode=rw", uri=True)
    try:
        db.execute("PRAGMA query_only=ON")
        require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "library integrity check failed")
        require(not db.execute("PRAGMA foreign_key_check").fetchall(), "library foreign key check failed")
        rows = db.execute("SELECT path, bytes, digest FROM matches").fetchall()
    finally:
        db.close()
    require(len(rows) == summary["demo_count"] == len(inputs) and
            sum(inputs.values()) == summary["total_input_bytes"] and
            {Path(path).absolute(): size for path, size, _ in rows} == inputs,
            "catalog does not match the input batch")
    caches = {p.name: p.lstat() for p in (home / "cache").glob("*.bhc")}
    require(caches.keys() == {key + ".bhc" for _, _, key in rows} and
            all(stat.S_ISREG(info.st_mode) and info.st_size > 0 for info in caches.values()) and
            sum(info.st_size for info in caches.values()) == summary["total_bhc_bytes"],
            "replay files disagree with catalog or profile")


def max_import_thread_budget(task_threads, active_lanes):
    """Upper bound on active_lanes * max_child_threads matching child_threads_for()."""
    if active_lanes <= 1:
        return task_threads
    ceil_budget = task_threads + active_lanes - 1
    return max(task_threads * 4 // 3, ceil_budget) if active_lanes >= 4 else ceil_budget


def validate_run(report, trace, mode, camera, scale, demo_size, home, soak=False, inputs=None,
                 require_camera_cut=False):
    validate_profile(report)
    counts = validate_trace(trace)
    require(report["mode"] == mode, "wrong profiling mode")
    a, f, w = (report[k] for k in ("import_summary", "frame_summary", "replay"))
    require(a["fallback_sequential_count"] == 0 and a["worker_restarts"] == 0, "unexpected retry or worker restart")
    require(f["dropped_frames"] == 0, "dropped frame")
    if mode == "import":
        n = a["demo_count"]
        validate_startup(trace, a)
        require(n > 0 and a["cached_count"] == 0 and a["wall_ns"] > 0, "expected a fresh library")
        require(a["max_child_peak_rss_bytes"] > 0 and a["import_wrapper_tax"] > 0, "missing import measurements")
        lanes = {e["tid"] for e in trace["traceEvents"] if e["name"] == "bh_parse"}
        max_budget = max_import_thread_budget(report["task_threads"], len(lanes))
        require(len(lanes) == a["active_lanes"] and 0 < len(lanes) * a["max_child_threads"] <= max_budget,
                "worker count disagrees with task budget")
        cpu = a["child_cpu_ns"]
        require(cpu["count"] == n and 0 < cpu["max_ns"] <= a["total_child_cpu_ns"] <= n * cpu["max_ns"],
                "inconsistent child CPU measurement")
        validate_import_times(trace, a)
        require(counts["bh_worker_seg"] == a["worker_segment_count"] > 0 and counts["stage_write"] > 0,
                "missing parser or staging events")
        require(counts["zero_duration_segment_count"] == a["zero_duration_segment_count"],
                "empty segment count disagrees with profile")
        for name in ("heap_allocs", "heap_bytes"):
            require(counts[name] == a["total_segment_" + name], "segment allocation trace disagrees with profile")
        require(a["total_segment_heap_bytes"] >= a["total_segment_heap_allocs"] > 0,
                "missing segment allocation counters")
        validate_storage(trace, report["sqlite"])
        validate_catalog(home, a, inputs)
        return
    require(w["recording_bytes"] == demo_size and w["width_px"] and w["height_px"], "wrong recording or empty surface")
    require(not w["hud"] and not w["layers"] and not w["xray"] and not w["during_import"], "unexpected overlays")
    require(a["demo_count"] == a["wall_ns"] == a["total_input_bytes"] == a["wall_throughput_gb_s"] == 0 and
            not counts["worker_request"] and not counts["catalog_update"], "unexpected import work during isolated replay")
    require(f["peak_vram_mib"] > 0, "missing Metal device allocations")
    for sample in [f, *f["hitches"]]:
        tested, culled = sample["hiz_tested"], sample["hiz_culled"]
        require(culled <= tested and sample["hiz_culled_pct"] == (100 * culled // tested if tested else 0),
                "inconsistent depth culling counts")
    if camera == "radar":
        require(not f["hiz_tested"] and not f["gpu_device_ns"]["count"], "unexpected 3D work on radar")
    require(counts["event_pump"] == (0 if mode == "benchmark" else counts["frame"]),
            "wrong number of foreground event intervals")
    validate_replay_times(trace, f, w.get("target_period_ns", 0), camera != "radar")
    if camera == "radar":
        require(w["view"] == w["renderer"] == "radar" and not w["camera"] and not w["quality"] and
                f["camera_subject_changes"] == 0, "unexpected radar workload")
    else:
        require(w["view"] == "world" and w["renderer"] == "pack" and w["camera"] == camera and w["quality"] == "high",
                "High map pack or camera unavailable")
        require(f["gpu_device_ns"]["count"] and counts["world_encode"], "missing GPU measurements")
        min_changes = 1 if (soak or require_camera_cut) else 0
        changes = f["camera_subject_changes"]
        require(changes >= min_changes, "missing camera subject change on transition workload")
        require(changes <= counts["seek"] + counts["frame"] + 1, "invalid subject count")
    require(counts["frame"] == f["frames_recorded"] > 0 and counts["gpu_encode"] and counts["ui_layout"],
            "missing playback samples")
    require(f["work_ns"]["count"] == f["frames_recorded"], "missing UI thread CPU time")
    requested = replay_samples(mode, soak)
    require(w["samples"] == requested, "unexpected replay length")
    if mode == "benchmark":
        require((w["width_px"], w["height_px"]) == (1440 * scale, 900 * scale), "wrong benchmark resolution")
        require(counts["seek"] == counts["frame"] == requested, "incomplete benchmark")
        require(counts["gpu_complete"] == 2 * requested, "incomplete readback")
    else:
        require(f["tick_advances"] == requested <= counts["frame"] and f["frame_interval_ns"]["count"] == counts["frame"],
                "incomplete live measurement")


def check_trial_inputs(runs):
    for r in runs[1:]:
        require(all(r[k] == runs[0][k] for k in ("replay", "cpu_model", "bloodhound_rev")) and
                r["import_summary"]["total_input_bytes"] == runs[0]["import_summary"]["total_input_bytes"],
                "inputs changed within a trial")


def median_profile(runs):
    # The comparator uses scalar measurements. The individual profiles retain
    # real snapshots. A synthetic median profile must not invent hitch events.
    def aggregate(values):
        first = values[0]
        if isinstance(first, dict):
            return {k: aggregate([v[k] for v in values]) for k in first}
        if isinstance(first, list):
            return []
        if isinstance(first, str) or type(first) is bool:
            require(all(v == first for v in values), "workload changed within a trial")
            return first
        return statistics.median(values)

    check_trial_inputs(runs)
    result = aggregate(runs)
    f = result["frame_summary"]
    f["hitch_count"] = f["seek_hitches"] + statistics.median(
        r["frame_summary"]["hitch_count"] - r["frame_summary"]["seek_hitches"] for r in runs)
    validate_profile(result)
    return result


TARGET_PROFILES = {
    "baseline": {
        "max_wall_ns": 270_000_000,
        "min_throughput_gb_s": 8.5,
        "max_wrapper_tax": 1.6,
        "max_child_rss_bytes": 500 * 2**20,
    },
    "target-11gbs": {
        "max_wall_ns": None,
        "min_throughput_gb_s": 11.0,
        "max_wrapper_tax": 1.4,
        "max_child_rss_bytes": 500 * 2**20,
    },
}


def evaluate_import_targets(trials, target_profile="baseline"):
    require(target_profile in TARGET_PROFILES, "unknown target profile")
    spec = TARGET_PROFILES[target_profile]
    # Even pair counts can produce fractional medians. Only aggregate the three
    # target measurements, never integer counters from a raw profile.
    a = {key: statistics.median(t["import_summary"][key] for t in trials)
         for key in ("wall_ns", "wall_throughput_gb_s", "import_wrapper_tax")}
    peak = max(t["import_summary"]["max_child_peak_rss_bytes"] for t in trials)
    wall_ok = spec["max_wall_ns"] is None or a["wall_ns"] < spec["max_wall_ns"]
    passed = (wall_ok and
              a["wall_throughput_gb_s"] >= spec["min_throughput_gb_s"] and
              a["import_wrapper_tax"] < spec["max_wrapper_tax"] and
              peak < spec["max_child_rss_bytes"])
    return {
        "profile": target_profile,
        "passed": passed,
        "min_throughput_gb_s": spec["min_throughput_gb_s"],
        "max_wrapper_tax": spec["max_wrapper_tax"],
        "max_child_rss_bytes": spec["max_child_rss_bytes"],
    }


def describe(r, trials, target_profile="baseline"):
    a, f = r["import_summary"], r["frame_summary"]
    if r["mode"] == "import":
        worst = max(t["import_summary"]["wall_ns"] for t in trials)
        peak = max(t["import_summary"]["max_child_peak_rss_bytes"] for t in trials)
        target = evaluate_import_targets(trials, target_profile)
        suffix = f" [target {target_profile}]" if target_profile != "baseline" else ""
        print(f'wall median/p95 {a["wall_ns"]/1e6:.2f}/{worst/1e6:.2f} ms, '
              f'entry to ready {a["entry_to_ready_ns"]/1e6:.2f} ms, '
              f'{a["wall_throughput_gb_s"]:.2f} GB/s, tax {a["import_wrapper_tax"]:.3f}x, '
              f'peak child {peak/2**20:.1f} MiB, child CPU {a["total_child_cpu_ns"]/1e9:.2f} s '
              f'({a["active_lanes"]} workers, {a["max_child_threads"]} threads each){suffix}')
        return target["passed"]

    radar = r["replay"]["view"] == "radar"
    if r["mode"] == "pace":
        metrics = ["work_ns", "frame_interval_ns"]
        within = f["work_ns"]["p95_ns"] < (1_000_000 if radar else 3_500_000)
    else:
        metrics = ["seek_submit_ns", "seek_complete_ns", "playback_submit_ns", "playback_complete_ns"]
        if radar:
            within = f["seek_complete_ns"]["p95_ns"] < 2_000_000 and f["playback_complete_ns"]["p95_ns"] < 1_800_000
        else:
            within = f["playback_submit_ns"]["p95_ns"] < 4_500_000
    hitches = [t["frame_summary"]["hitch_count"] for t in trials]
    values = [f'{k[:-3]} {f[k]["p50_ns"]/1e6:.2f}/{f[k]["p95_ns"]/1e6:.2f}' for k in metrics]
    startup = f'first frame {f["first_frame_ns"]/1e6:.2f} ms'
    if r["mode"] == "pace":
        startup += f', ready {f["playback_ready_ns"]/1e6:.2f} ms'
    heap = f["playback_heap"]
    allocations = f'{heap["allocating_samples"]}/{heap["samples"]} playback frames allocated'
    print(startup + ", p50/p95 ms " + ", ".join(values) + f", hitches {hitches}, {allocations}")
    return within and max(hitches) == 0


# A metric breaches the median only if at least two measured runs crossed
# its threshold. Unknown errors, drops and missing data are never outvoted.
COMPARABLE = set("""
peak_rss_bytes import.max_child_peak_rss_bytes import.wall_ns import.entry_to_ready_ns import.total_import_ns import.bh_parse_ns
frame.first_frame_ns frame.playback_ready_ns frame.frame_interval_ns frame.work_ns frame.seek_submit_ns frame.seek_complete_ns
frame.playback_submit_ns frame.playback_complete_ns frame.seek_hitches frame.playback_hitches
frame.playback_allocs frame.playback_bytes frame.seek_allocs frame.seek_bytes""".split())


# Successful runs have a small, fixed diagnostic vocabulary. Treat an
# unexpected message as private and never repeat it to the terminal.
DIAGNOSTIC = re.compile(
    rb"first_frame_us=\d+  pixels=\d+x\d+  rounds=\d+|"
    rb"Window playback   [0-9.]+ frames/s   [0-9.]+ changed ticks/s   presented=\d+|"
    rb"(?:(?:seek|playback)_(?:state|submit|complete)|playback_interval|while_importing|tick_to_submit)"
    rb"  n=\d+  median_us=\d+  p95_us=\d+  p99_us=\d+  max_us=\d+|"
    rb"Excluded \d+ seeks without a recorded camera pose\.|"
    rb"Baseline check passed \(within \+10% p95 latency, \+5% RSS, 0 sequential fallbacks\)\.|"
    rb"Performance regression detected against baseline:|"
    rb"  - (?:frame|import)\.[a-z_]+ increased|"
    rb"  - (?:(?:frame|import)\.)?[a-z_]+ regressed from \d+ to \d+ \(limit (?:\+10% latency|\+5% RSS)\)"
)


def check_result(proc, comparing):
    require(all(DIAGNOSTIC.fullmatch(line) for line in proc.stderr.splitlines()),
            "unexpected diagnostic, private data or invalid workload")
    if proc.returncode == 0:
        require(not comparing or b"Baseline check passed" in proc.stderr, "comparison did not run")
        return set()
    require(comparing and proc.returncode == 8, f"application exited with code {proc.returncode}")
    errors = [line[4:] for line in proc.stderr.decode(errors="replace").splitlines() if line.startswith("  - ")]
    require(errors, "baseline read or comparison failed")
    labels = set()
    for error in errors:
        label = error.split()[0]
        require(label in COMPARABLE and (" regressed from " in error or error.endswith(" increased")),
                "incompatible workload or missing baseline measurement")
        labels.add(label)
    return labels


def fail_interrupted(proc, trace, opts, label):
    # Keep a paused window's measurements separate from every comparison
    # input, including when the stall happened during warmup.
    report = decode(proc.stdout)
    events = decode(trace.read_bytes())
    validate_profile(report)
    counts = validate_trace(events)
    requested = replay_samples("pace", opts.soak)
    f = report["frame_summary"]
    done = f["tick_advances"]
    require(report["mode"] == "pace" and report["replay"]["samples"] == requested > done and
            counts["frame"] == f["frames_recorded"] > 0, "invalid interruption report")
    message = f"Playback measurement interrupted after {done} of {requested} tick advances."
    lines = proc.stderr.splitlines()
    require(lines and lines[-1] == message.encode() and
            all(DIAGNOSTIC.fullmatch(line) or line == b"No recorded camera pose at the current playback tick."
                for line in lines[:-1]), "invalid interruption diagnostic")
    if opts.output:
        (opts.output / f"{label}.interrupted.json").write_text(json.dumps(report, separators=(",", ":")))
        (opts.output / f"{label}.interrupted.trace.json").write_text(json.dumps(events, separators=(",", ":")))
    raise GateFailure(message)


_PATH_VALUE_RE = re.compile(
    r"(?:^|[\s\"'=:])(?:/[^\s/]+|~/|[A-Za-z]:\\|\.\./)"
    r"|\.(?:dem|bhc|sqlite3?|db|nav|mesh|vpk)\b",
    re.IGNORECASE,
)
_STEAM64_STR_RE = re.compile(r"\b76561[12]\d{11}\b")
_PRIVATE_KEY_RE = re.compile(
    r"(?:^|_)(?:player|steam|steam64|account|nickname|persona|username|user_id|author|owner|email|"
    r"path|filepath|file|filename|demo_name|recording_name|hostname|host|cwd|home|dir)(?:$|_)",
    re.IGNORECASE,
)
_WORKLOAD_IDS = ("import_resident", "import_full_corpus", "import_batch")
_COMPARISON_MODES = ("same_binary_control", "alternating_revision")
_RESIDENCY_CLASSES = ("low_page_in", "high_page_in", "unknown_residency")
_RAW_FAILED_LABELS = (
    "import.wall_ns",
    "import.entry_to_ready_ns",
    "import.total_import_ns",
    "import.bh_parse_ns",
    "peak_rss_bytes",
    "import.max_child_peak_rss_bytes",
    "import.fallback_sequential_count",
)
DEFAULT_CPU_MATCH_TOL = 0.05
DEFAULT_GAP_THRESHOLD = 0.25
DEFAULT_CPU_TIME_THRESHOLD = 0.10
DEFAULT_PAGE_IN_THRESHOLD = 64
DEFAULT_MIN_MATCHED_PAIRS = 3


def assert_no_pii_or_paths(obj, forbidden_tokens=()):
    """Reject paths, recording extensions, private keys, Steam64 IDs, or caller-supplied tokens."""
    tokens = [t for t in forbidden_tokens if t and len(t) >= 3]

    def walk(value):
        if isinstance(value, dict):
            for key, item in value.items():
                require(isinstance(key, str) and not _PRIVATE_KEY_RE.search(key),
                        "private identifier key in comparison output")
                for tok in tokens:
                    require(tok not in key, "forbidden token in comparison output")
                walk(item)
        elif isinstance(value, list):
            for item in value:
                walk(item)
        elif isinstance(value, str):
            require(not _PATH_VALUE_RE.search(value), "file path or recording name in comparison output")
            require(not _STEAM64_STR_RE.search(value), "player identifier in comparison output")
            for tok in tokens:
                require(tok not in value, "forbidden token in comparison output")
        elif type(value) is int:
            require(not 76561197960265728 <= value < 76561202255233024,
                    "player identifier in comparison output")
        elif value is None or type(value) is bool:
            return
        elif type(value) is float:
            require(math.isfinite(value), "non-finite float in comparison output")
        else:
            raise GateFailure("unexpected value type in comparison output")

    walk(obj)


def _snapshot_rusage():
    if resource is None:
        return None
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (round(r.ru_utime * 1e9), round(r.ru_stime * 1e9), int(r.ru_majflt), int(r.ru_minflt))


def _rusage_delta(before, after):
    if before is None or after is None:
        return None
    du, ds, dmaj, dmin = (a - b for b, a in zip(before, after))
    if min(du, ds, dmaj, dmin) < 0:
        return None
    return {
        "user_cpu_ns": du,
        "sys_cpu_ns": ds,
        "cpu_time_ns": du + ds,
        "page_ins": dmaj,
        "minor_faults": dmin,
    }


def _effective_cores(cpu_ns, wall_ns):
    if cpu_ns is None or wall_ns is None or cpu_ns < 0 or wall_ns <= 0:
        return None
    return cpu_ns / wall_ns


def _pct_delta(base, cand):
    if base is None or cand is None or base <= 0:
        return None
    return (cand - base) / base * 100.0


def _pct_summary(values):
    clean = sorted(v for v in values if v is not None)
    if not clean:
        return None
    n = len(clean)
    return {
        "count": n,
        "p50": clean[(n - 1) // 2],
        "p95": clean[(95 * n - 1) // 100],
        "max": clean[-1],
    }


def classify_residency(page_ins, page_in_threshold=DEFAULT_PAGE_IN_THRESHOLD):
    if page_ins is None:
        return "unknown_residency"
    require(type(page_ins) is int and page_ins >= 0, "invalid page-in count")
    return "low_page_in" if page_ins <= page_in_threshold else "high_page_in"


def build_import_sample(report, *, arm, pair_index, process_wall_ns=None, rusage_delta=None,
                        raw_failed_metrics=()):
    """Build an anonymized import sample keeping process, import, and parser windows separate."""
    validate_profile(report)
    require(report["mode"] == "import", "CPU-service comparison requires import mode")
    require(type(pair_index) is int and pair_index >= 0, "invalid pair index")
    a = report["import_summary"]
    missing = []
    user_ns = sys_ns = proc_cpu_ns = page_ins = minor_faults = None
    if rusage_delta is not None:
        user_ns = rusage_delta.get("user_cpu_ns")
        sys_ns = rusage_delta.get("sys_cpu_ns")
        proc_cpu_ns = rusage_delta.get("cpu_time_ns")
        page_ins = rusage_delta.get("page_ins")
        minor_faults = rusage_delta.get("minor_faults")
    if process_wall_ns is None or process_wall_ns <= 0:
        missing.append("process_window.wall_ns")
    if proc_cpu_ns is None:
        missing.append("process_window.cpu_time_ns")
    if page_ins is None:
        missing.append("process_window.page_ins")
    if a["wall_ns"] <= 0:
        missing.append("import_phase.wall_ns")
    if a["total_child_cpu_ns"] <= 0:
        missing.append("import_phase.child_cpu_ns")
    proc_ec = _effective_cores(proc_cpu_ns, process_wall_ns)
    import_ec = _effective_cores(a["total_child_cpu_ns"], a["wall_ns"])
    failed = sorted(set(raw_failed_metrics))
    for label in failed:
        require(label in _RAW_FAILED_LABELS, "unexpected raw failure label")
    return {
        "arm": arm,
        "pair_index": pair_index,
        "cpu_available_cores": report["cpu_cores"],
        "worker_config": {
            "active_lanes": a["active_lanes"],
            "max_child_threads": a["max_child_threads"],
            "task_threads": report["task_threads"],
        },
        "demo_count": a["demo_count"],
        "total_input_bytes": a["total_input_bytes"],
        "peak_rss_bytes": report["peak_rss_bytes"],
        "fallback_sequential_count": a["fallback_sequential_count"],
        "process_window": {
            "wall_ns": process_wall_ns,
            "cpu_time_ns": proc_cpu_ns,
            "user_cpu_ns": user_ns,
            "sys_cpu_ns": sys_ns,
            "page_ins": page_ins,
            "minor_faults": minor_faults,
            "effective_cores": proc_ec,
        },
        "import_phase": {
            "wall_ns": a["wall_ns"],
            "entry_to_ready_ns": a["entry_to_ready_ns"],
            "total_import_p95_ns": a["total_import_ns"]["p95_ns"],
            "child_cpu_ns": a["total_child_cpu_ns"],
            "effective_cores": import_ec,
            "wall_throughput_gb_s": a["wall_throughput_gb_s"],
            "import_wrapper_tax": a["import_wrapper_tax"],
            "max_child_peak_rss_bytes": a["max_child_peak_rss_bytes"],
        },
        "parser_phase": {
            "bh_parse_p50_ns": a["bh_parse_ns"]["p50_ns"],
            "bh_parse_p95_ns": a["bh_parse_ns"]["p95_ns"],
            "bh_parse_max_ns": a["bh_parse_ns"]["max_ns"],
            "bh_parse_gb_s": a["bh_parse_gb_s"],
        },
        "raw_failed_metrics": failed,
        "missing_counters": sorted(missing),
    }


def check_pair_raw_regressions(base_sample, cand_sample):
    """Evaluate raw baseline thresholds (+10% latency, +5% RSS, 0 sequential fallbacks) for a pair."""
    require(base_sample["total_input_bytes"] == cand_sample["total_input_bytes"] and
            base_sample["demo_count"] == cand_sample["demo_count"],
            "input corpus changed between paired runs")
    require(base_sample["worker_config"] == cand_sample["worker_config"],
            "worker or thread settings differ between paired runs")
    failed = set(cand_sample["raw_failed_metrics"])
    b_imp, c_imp = base_sample["import_phase"], cand_sample["import_phase"]
    b_par, c_par = base_sample["parser_phase"], cand_sample["parser_phase"]
    for label, bv, cv in (
        ("import.wall_ns", b_imp["wall_ns"], c_imp["wall_ns"]),
        ("import.entry_to_ready_ns", b_imp["entry_to_ready_ns"], c_imp["entry_to_ready_ns"]),
        ("import.total_import_ns", b_imp["total_import_p95_ns"], c_imp["total_import_p95_ns"]),
        ("import.bh_parse_ns", b_par["bh_parse_p95_ns"], c_par["bh_parse_p95_ns"]),
    ):
        if bv > 0 and cv > bv * 1.10:
            failed.add(label)
    for label, bv, cv in (
        ("peak_rss_bytes", base_sample["peak_rss_bytes"], cand_sample["peak_rss_bytes"]),
        ("import.max_child_peak_rss_bytes", b_imp["max_child_peak_rss_bytes"], c_imp["max_child_peak_rss_bytes"]),
    ):
        if bv > 0 and cv > bv * 1.05:
            failed.add(label)
    if cand_sample["fallback_sequential_count"] > 0:
        failed.add("import.fallback_sequential_count")
    return sorted(failed)


def compare_import_pairs(
    pairs,
    *,
    mode="alternating_revision",
    workload_id="import_batch",
    cpu_match_tol=DEFAULT_CPU_MATCH_TOL,
    gap_threshold=DEFAULT_GAP_THRESHOLD,
    cpu_time_threshold=DEFAULT_CPU_TIME_THRESHOLD,
    page_in_threshold=DEFAULT_PAGE_IN_THRESHOLD,
    min_matched_pairs=DEFAULT_MIN_MATCHED_PAIRS,
    target_profile="baseline",
    cand_target_check=None,
):
    """Compare paired import samples with raw and CPU-service-matched reporting kept separate."""
    require(mode in _COMPARISON_MODES, "unknown comparison mode")
    require(workload_id in _WORKLOAD_IDS, "unknown workload id")
    require(target_profile in TARGET_PROFILES, "unknown target profile")
    require(0.0 <= cpu_match_tol <= 1.0 and 0.0 < gap_threshold <= 5.0 and
            0.0 < cpu_time_threshold <= 5.0 and page_in_threshold >= 0 and min_matched_pairs >= 1,
            "invalid comparison thresholds")
    arm_labels = ({"baseline": "control_a", "candidate": "control_b"}
                  if mode == "same_binary_control" else
                  {"baseline": "baseline", "candidate": "candidate"})
    buckets = {
        name: {
            "pair_count": 0,
            "matched_pair_count": 0,
            "excluded_counts": {},
            "largest_gap_pct": None,
            "largest_unexplained_gap_pct": None,
            "gaps_over_threshold_count": 0,
            "pairs": [],
        }
        for name in _RESIDENCY_CLASSES
    }
    raw_wall_deltas, raw_decode_deltas, raw_regressions = [], [], []
    raw_failed_metrics = set()
    missing_counters = set()
    worker_config = None
    cpu_available_cores = 0
    low_matched_count = 0
    low_unexplained_count = 0
    cpu_time_regression_count = 0
    raw_pair_failure_count = 0

    for base, cand in pairs:
        require(base["pair_index"] == cand["pair_index"], "mismatched pair index")
        failed = check_pair_raw_regressions(base, cand)
        if worker_config is None:
            worker_config = dict(base["worker_config"])
            cpu_available_cores = base["cpu_available_cores"]
        else:
            require(worker_config == base["worker_config"],
                    "worker or thread settings changed across pairs")
        missing_counters.update(base["missing_counters"])
        missing_counters.update(cand["missing_counters"])

        base_page = base["process_window"]["page_ins"]
        cand_page = cand["process_window"]["page_ins"]
        b_res = classify_residency(base_page, page_in_threshold)
        c_res = classify_residency(cand_page, page_in_threshold)
        if b_res == "high_page_in" or c_res == "high_page_in":
            residency = "high_page_in"
        elif b_res == "low_page_in" and c_res == "low_page_in":
            residency = "low_page_in"
        else:
            residency = "unknown_residency"

        # Match CPU service over the SAME window on both runs; never mix windows.
        b_proc_ec = base["process_window"]["effective_cores"]
        c_proc_ec = cand["process_window"]["effective_cores"]
        b_imp_ec = base["import_phase"]["effective_cores"]
        c_imp_ec = cand["import_phase"]["effective_cores"]
        if b_proc_ec is not None and c_proc_ec is not None:
            base_ec, cand_ec, ec_source = b_proc_ec, c_proc_ec, "process_window"
            base_cpu_ns = base["process_window"]["cpu_time_ns"]
            cand_cpu_ns = cand["process_window"]["cpu_time_ns"]
        elif b_imp_ec is not None and c_imp_ec is not None:
            base_ec, cand_ec, ec_source = b_imp_ec, c_imp_ec, "import_phase"
            base_cpu_ns = base["import_phase"]["child_cpu_ns"]
            cand_cpu_ns = cand["import_phase"]["child_cpu_ns"]
        else:
            base_ec, cand_ec, ec_source = None, None, "unavailable"
            base_cpu_ns = cand_cpu_ns = None

        b_wall = base["import_phase"]["wall_ns"]
        c_wall = cand["import_phase"]["wall_ns"]
        wall_delta_pct = _pct_delta(b_wall, c_wall)
        b_decode = base["parser_phase"]["bh_parse_p50_ns"]
        c_decode = cand["parser_phase"]["bh_parse_p50_ns"]
        decode_delta_pct = _pct_delta(b_decode, c_decode)
        cpu_time_delta_pct = _pct_delta(base_cpu_ns, cand_cpu_ns)

        raw_wall_deltas.append(wall_delta_pct)
        raw_decode_deltas.append(decode_delta_pct)
        raw_failed = bool(failed)
        if raw_failed:
            raw_pair_failure_count += 1
            raw_failed_metrics.update(failed)
        gap_candidates = [g for g in (wall_delta_pct, decode_delta_pct) if g is not None]
        worst_gap_pct = max(gap_candidates) if gap_candidates else None
        gap_pct_threshold = gap_threshold * 100.0
        cpu_time_pct_threshold = cpu_time_threshold * 100.0

        if raw_failed or (worst_gap_pct is not None and worst_gap_pct >= gap_pct_threshold):
            raw_regressions.append({
                "pair_index": base["pair_index"],
                "residency_class": residency,
                "wall_delta_pct": wall_delta_pct,
                "decode_delta_pct": decode_delta_pct,
                "cpu_time_delta_pct": cpu_time_delta_pct,
                "base_effective_cores": base_ec,
                "cand_effective_cores": cand_ec,
                "failed_metrics": failed,
            })

        exclusion_reason = ""
        ec_diff_pct = None
        cpu_matched = False
        if b_wall <= 0 or c_wall <= 0:
            exclusion_reason = "missing_wall_ns"
        elif base_ec is None or cand_ec is None or base_ec <= 0 or cand_ec <= 0:
            exclusion_reason = "missing_effective_cores"
        else:
            ec_diff_pct = abs(cand_ec - base_ec) / max(base_ec, cand_ec) * 100.0
            if ec_diff_pct <= cpu_match_tol * 100.0:
                cpu_matched = True
            else:
                exclusion_reason = "cpu_service_mismatch"

        over_gap = worst_gap_pct is not None and worst_gap_pct >= gap_pct_threshold
        extra_cpu = cpu_time_delta_pct is not None and cpu_time_delta_pct >= cpu_time_pct_threshold
        if ec_source == "unavailable" or residency == "unknown_residency":
            inferred_cause = "unknown_missing_counters"
        elif cpu_matched and (over_gap or extra_cpu or raw_failed):
            inferred_cause = "inferred_extra_work_regression"
        elif residency == "high_page_in" and (over_gap or raw_failed):
            inferred_cause = "inferred_page_in_contention"
        elif not cpu_matched and (over_gap or raw_failed):
            inferred_cause = "inferred_cpu_service_shift"
        elif cpu_matched:
            inferred_cause = "matched_no_regression"
        else:
            inferred_cause = "inferred_cpu_service_shift"

        bucket = buckets[residency]
        bucket["pair_count"] += 1
        if worst_gap_pct is not None:
            if bucket["largest_gap_pct"] is None or worst_gap_pct > bucket["largest_gap_pct"]:
                bucket["largest_gap_pct"] = worst_gap_pct
        if cpu_matched:
            bucket["matched_pair_count"] += 1
            if worst_gap_pct is not None:
                if (bucket["largest_unexplained_gap_pct"] is None or
                        worst_gap_pct > bucket["largest_unexplained_gap_pct"]):
                    bucket["largest_unexplained_gap_pct"] = worst_gap_pct
            if over_gap:
                bucket["gaps_over_threshold_count"] += 1
            if residency == "low_page_in":
                low_matched_count += 1
                if over_gap:
                    low_unexplained_count += 1
                if extra_cpu:
                    cpu_time_regression_count += 1
        else:
            counts = bucket["excluded_counts"]
            counts[exclusion_reason] = counts.get(exclusion_reason, 0) + 1

        bucket["pairs"].append({
            "pair_index": base["pair_index"],
            "residency_class": residency,
            "base_wall_ns": b_wall,
            "cand_wall_ns": c_wall,
            "wall_delta_pct": wall_delta_pct,
            "decode_delta_pct": decode_delta_pct,
            "cpu_time_delta_pct": cpu_time_delta_pct,
            "cpu_match_source": ec_source,
            "base_effective_cores": base_ec,
            "cand_effective_cores": cand_ec,
            "effective_cores_diff_pct": ec_diff_pct,
            "base_page_ins": base_page,
            "cand_page_ins": cand_page,
            "cpu_matched": cpu_matched,
            "exclusion_reason": exclusion_reason,
            "raw_failed": raw_failed,
            "failed_metrics": failed,
            "inferred_cause": inferred_cause,
        })

    if not pairs:
        raw_verdict = "INCONCLUSIVE"
    elif raw_pair_failure_count > 0:
        raw_verdict = "FAIL"
    else:
        raw_verdict = "PASS"

    if low_unexplained_count > 0:
        cpu_matched_verdict = "INVESTIGATE"
        verdict_reason = "cpu_matched_low_page_in_gap"
    elif cpu_time_regression_count > 0:
        cpu_matched_verdict = "INVESTIGATE"
        verdict_reason = "cpu_time_regression_with_matched_service"
    elif low_matched_count < min_matched_pairs:
        cpu_matched_verdict = "INCONCLUSIVE"
        verdict_reason = "insufficient_matched_low_page_in_pairs"
    else:
        cpu_matched_verdict = "PASS"
        verdict_reason = "matched_low_page_in_within_threshold"

    if cpu_matched_verdict == "INVESTIGATE":
        verdict = "INVESTIGATE"
    elif mode == "alternating_revision" and raw_verdict == "FAIL":
        verdict = "INVESTIGATE"
        verdict_reason = (
            "raw_regression_observed_under_contention"
            if cpu_matched_verdict == "PASS"
            else "raw_regression_with_insufficient_matched_pairs"
        )
    elif cpu_matched_verdict == "INCONCLUSIVE":
        verdict = "INCONCLUSIVE"
    else:
        verdict = "PASS"
        if mode == "same_binary_control" and raw_verdict == "FAIL":
            verdict_reason = "control_matched_clean_contention_observed"

    if cand_target_check is None:
        spec = TARGET_PROFILES[target_profile]
        cand_target_check = {
            "profile": target_profile,
            "passed": False,
            "min_throughput_gb_s": spec["min_throughput_gb_s"],
            "max_wrapper_tax": spec["max_wrapper_tax"],
            "max_child_rss_bytes": spec["max_child_rss_bytes"],
        }

    report = {
        "schema_version": 1,
        "mode": mode,
        "workload_id": workload_id,
        "arm_labels": arm_labels,
        "cpu_available_cores": cpu_available_cores,
        "worker_config": worker_config or {"active_lanes": 0, "max_child_threads": 0, "task_threads": 0},
        "cpu_match_tolerance": cpu_match_tol,
        "gap_threshold": gap_threshold,
        "cpu_time_threshold": cpu_time_threshold,
        "page_in_threshold": page_in_threshold,
        "min_matched_pairs": min_matched_pairs,
        "counter_scopes": {
            "process_window": "process_rusage_delta",
            "import_phase": "profile_import_summary",
            "parser_phase": "bh_parse_inner_phase",
        },
        "missing_counters": sorted(missing_counters),
        "raw_summary": {
            "pair_count": len(pairs),
            "raw_failure_count": raw_pair_failure_count,
            "raw_failed_metrics": sorted(raw_failed_metrics),
            "raw_wall_delta_pct": _pct_summary(raw_wall_deltas),
            "raw_decode_delta_pct": _pct_summary(raw_decode_deltas),
            "raw_regressions": raw_regressions,
        },
        "residency_buckets": buckets,
        "raw_verdict": raw_verdict,
        "cpu_matched_verdict": cpu_matched_verdict,
        "verdict": verdict,
        "verdict_reason": verdict_reason,
        "target_check": cand_target_check,
        "caveat": "wall_ns minus cpu_time_ns is not scheduler delay",
    }
    validate_comparison_report(report)
    return report


def validate_comparison_report(report):
    """Closed schema and PII/path verification for anonymized import comparison reports."""
    fields(report, (
        "schema_version mode workload_id arm_labels cpu_available_cores worker_config "
        "cpu_match_tolerance gap_threshold cpu_time_threshold page_in_threshold min_matched_pairs "
        "counter_scopes missing_counters raw_summary residency_buckets "
        "raw_verdict cpu_matched_verdict verdict verdict_reason target_check caveat"
    ))
    require(report["schema_version"] == 1)
    require(report["mode"] in _COMPARISON_MODES)
    require(report["workload_id"] in _WORKLOAD_IDS)
    require(report["raw_verdict"] in ("PASS", "FAIL", "INCONCLUSIVE"))
    require(report["cpu_matched_verdict"] in ("PASS", "INVESTIGATE", "INCONCLUSIVE"))
    require(report["verdict"] in ("PASS", "INVESTIGATE", "INCONCLUSIVE"))
    require(report["verdict_reason"] in (
        "cpu_matched_low_page_in_gap",
        "cpu_time_regression_with_matched_service",
        "insufficient_matched_low_page_in_pairs",
        "matched_low_page_in_within_threshold",
        "raw_regression_observed_under_contention",
        "raw_regression_with_insufficient_matched_pairs",
        "control_matched_clean_contention_observed",
    ))
    require(report["caveat"] == "wall_ns minus cpu_time_ns is not scheduler delay")
    require(set(report["residency_buckets"].keys()) == set(_RESIDENCY_CLASSES))
    fields(report["arm_labels"], "baseline candidate")
    require(report["arm_labels"]["baseline"] in ("control_a", "baseline") and
            report["arm_labels"]["candidate"] in ("control_b", "candidate"))
    fields(report["worker_config"], "active_lanes max_child_threads task_threads")
    fields(report["counter_scopes"], "process_window import_phase parser_phase")
    require(report["counter_scopes"] == {
        "process_window": "process_rusage_delta",
        "import_phase": "profile_import_summary",
        "parser_phase": "bh_parse_inner_phase",
    })
    require(all(m in (
        "process_window.wall_ns", "process_window.cpu_time_ns", "process_window.page_ins",
        "import_phase.wall_ns", "import_phase.child_cpu_ns",
    ) for m in report["missing_counters"]))
    fields(report["raw_summary"], (
        "pair_count raw_failure_count raw_failed_metrics raw_wall_delta_pct raw_decode_delta_pct raw_regressions"
    ))
    require(all(m in _RAW_FAILED_LABELS for m in report["raw_summary"]["raw_failed_metrics"]))
    for reg in report["raw_summary"]["raw_regressions"]:
        fields(reg, (
            "pair_index residency_class wall_delta_pct decode_delta_pct cpu_time_delta_pct "
            "base_effective_cores cand_effective_cores failed_metrics"
        ))
        require(reg["residency_class"] in _RESIDENCY_CLASSES)
        require(all(m in _RAW_FAILED_LABELS for m in reg["failed_metrics"]))
    fields(report["target_check"], "profile passed min_throughput_gb_s max_wrapper_tax max_child_rss_bytes")
    require(report["target_check"]["profile"] in TARGET_PROFILES)
    require(type(report["target_check"]["passed"]) is bool)
    for bucket in report["residency_buckets"].values():
        fields(bucket, (
            "pair_count matched_pair_count excluded_counts largest_gap_pct "
            "largest_unexplained_gap_pct gaps_over_threshold_count pairs"
        ))
        require(all(k in ("cpu_service_mismatch", "missing_effective_cores", "missing_wall_ns")
                    for k in bucket["excluded_counts"]))
        for entry in bucket["pairs"]:
            fields(entry, (
                "pair_index residency_class base_wall_ns cand_wall_ns wall_delta_pct decode_delta_pct "
                "cpu_time_delta_pct cpu_match_source base_effective_cores cand_effective_cores "
                "effective_cores_diff_pct base_page_ins cand_page_ins cpu_matched exclusion_reason "
                "raw_failed failed_metrics inferred_cause"
            ))
            require(entry["residency_class"] in _RESIDENCY_CLASSES)
            require(entry["cpu_match_source"] in ("process_window", "import_phase", "unavailable"))
            require(entry["exclusion_reason"] in (
                "", "cpu_service_mismatch", "missing_effective_cores", "missing_wall_ns"
            ))
            require(entry["inferred_cause"] in (
                "matched_no_regression", "inferred_extra_work_regression",
                "inferred_cpu_service_shift", "inferred_page_in_contention",
                "unknown_missing_counters",
            ))
            require(all(m in _RAW_FAILED_LABELS for m in entry["failed_metrics"]))
    # All keys and string values above are restricted to closed enums, so no caller path
    # or identifier can enter the report. Run the generic PII/path scrubber too.
    assert_no_pii_or_paths(report)


def _format_pct(value):
    return "n/a" if value is None else f"{value:+.2f}%"


def describe_comparison(report):
    raw = report["raw_summary"]
    low = report["residency_buckets"]["low_page_in"]
    high = report["residency_buckets"]["high_page_in"]
    unk = report["residency_buckets"]["unknown_residency"]
    print(f'import comparison [{report["mode"]}] workload={report["workload_id"]} '
          f'pairs={raw["pair_count"]} verdict={report["verdict"]} '
          f'(raw={report["raw_verdict"]}, cpu_matched={report["cpu_matched_verdict"]}) '
          f'reason={report["verdict_reason"]}')
    print(f'  raw: failures={raw["raw_failure_count"]}/{raw["pair_count"]} '
          f'metrics={raw["raw_failed_metrics"]} '
          f'wall_p50={_format_pct(raw["raw_wall_delta_pct"]["p50"] if raw["raw_wall_delta_pct"] else None)} '
          f'decode_p50={_format_pct(raw["raw_decode_delta_pct"]["p50"] if raw["raw_decode_delta_pct"] else None)}')
    print(f'  low_page_in: pairs={low["pair_count"]} matched={low["matched_pair_count"]} '
          f'excluded={low["excluded_counts"]} '
          f'largest_unexplained_gap={_format_pct(low["largest_unexplained_gap_pct"])} '
          f'gaps_over_threshold={low["gaps_over_threshold_count"]}')
    print(f'  high_page_in: pairs={high["pair_count"]} matched={high["matched_pair_count"]} '
          f'excluded={high["excluded_counts"]} '
          f'unknown_residency: pairs={unk["pair_count"]}')
    if report["missing_counters"]:
        print(f'  missing_counters={report["missing_counters"]}')
    tc = report["target_check"]
    print(f'  target[{tc["profile"]}]={"PASS" if tc["passed"] else "MISS"} '
          f'(>={tc["min_throughput_gb_s"]} GB/s, <{tc["max_wrapper_tax"]}x tax, '
          f'<{tc["max_child_rss_bytes"] // 2**20} MiB RSS)')


def _run_import_once(binary, corpus, demo_size, inputs):
    with tempfile.TemporaryDirectory() as private:
        root = Path(private)
        data = root / "library"
        trace = root / "trace.json"
        command = [str(binary), "--profile-json", "--no-restore", "--import", str(corpus), "--trace", str(trace)]
        before_ru = _snapshot_rusage()
        t0 = time.monotonic_ns()
        proc = subprocess.run(command, capture_output=True, timeout=180,
                              env=dict(os.environ, DEADEYE_HOME=str(data)))
        wall_ns = time.monotonic_ns() - t0
        after_ru = _snapshot_rusage()
        check_result(proc, False)
        report = decode(proc.stdout)
        events = decode(trace.read_bytes())
        validate_run(report, events, "import", "", 1, demo_size, data, False, inputs)
        return report, events, wall_ns, _rusage_delta(before_ru, after_ru)


def run_import_comparison(opts, mode, candidate_bin):
    require(candidate_bin.is_file(), "candidate binary not found")
    inputs = corpus_files(opts.corpus)
    demo_size = opts.demo.stat().st_size
    arm_labels = ({"baseline": "control_a", "candidate": "control_b"}
                  if mode == "same_binary_control" else
                  {"baseline": "baseline", "candidate": "candidate"})
    # One warmup pass per arm, excluded from the paired dataset.
    _run_import_once(opts.binary, opts.corpus, demo_size, inputs)
    _run_import_once(candidate_bin, opts.corpus, demo_size, inputs)
    pairs = []
    cand_reports = []
    for pair_idx in range(opts.pairs):
        order = (
            [(arm_labels["baseline"], opts.binary), (arm_labels["candidate"], candidate_bin)]
            if pair_idx % 2 == 0 else
            [(arm_labels["candidate"], candidate_bin), (arm_labels["baseline"], opts.binary)]
        )
        samples = {}
        for arm_name, binary in order:
            report, events, proc_wall_ns, ru_delta = _run_import_once(binary, opts.corpus, demo_size, inputs)
            sample = build_import_sample(
                report, arm=arm_name, pair_index=pair_idx,
                process_wall_ns=proc_wall_ns, rusage_delta=ru_delta,
            )
            samples[arm_name] = sample
            if arm_name == arm_labels["candidate"]:
                cand_reports.append(report)
            if opts.output:
                (opts.output / f"{arm_name}.pair{pair_idx}.json").write_text(
                    json.dumps(report, separators=(",", ":"))
                )
                (opts.output / f"{arm_name}.pair{pair_idx}.trace.json").write_text(
                    json.dumps(events, separators=(",", ":"))
                )
        pairs.append((samples[arm_labels["baseline"]], samples[arm_labels["candidate"]]))
    check_trial_inputs(cand_reports)
    cand_target = evaluate_import_targets(cand_reports, opts.target_profile)
    comparison = compare_import_pairs(
        pairs,
        mode=mode,
        workload_id=opts.workload_id,
        cpu_match_tol=opts.cpu_match_tol,
        gap_threshold=opts.gap_threshold,
        cpu_time_threshold=opts.cpu_time_threshold,
        page_in_threshold=opts.page_in_threshold,
        min_matched_pairs=opts.min_matched_pairs,
        target_profile=opts.target_profile,
        cand_target_check=cand_target,
    )
    if opts.output:
        (opts.output / "comparison.json").write_text(json.dumps(comparison, separators=(",", ":")) + "\n")
    describe_comparison(comparison)
    if comparison["verdict"] != "PASS":
        raise GateFailure(f"comparison verdict {comparison['verdict']} ({comparison['verdict_reason']})")
    if opts.require_targets and not cand_target["passed"]:
        raise GateFailure(f"target profile {opts.target_profile} missed")


LIBRARY_SIZES = (2_000, 10_000)
LIBRARY_TRIALS = 7
LIBRARY_FLOORS_NS = {"library_open_ns": 2_000_000, "catalog_update_ns": 2_000_000}


def seed_library(db, size):
    # Only the real demo needs a cache. The other rows exercise catalog
    # decoding, search indexing, bookmark joins and update costs at scale.
    [(key, path)] = db.execute("SELECT digest, path FROM matches")
    db.executemany("""INSERT INTO matches
        (digest,path,bytes,mtime,map,team_a,team_b,score_a,score_b,rounds,players)
        VALUES(?,?,12345,1672531200,'de_mirage','Azure','Golden',13,11,24,
               'Sable Tähti Cloud Oak Cedar Rain Snow Forest Lake Sky')""",
                   ((f"{i:048x}", f"match-{i}.dem") for i in range(1, size)))
    db.execute("UPDATE matches SET favorite=1, tick=1000, player='42', reviewed=rowid")
    db.execute("""INSERT INTO notes(digest,tick,player,round_no,body)
                  SELECT digest,900,'42',1,'Check the rotation' FROM matches""")
    return key, path


def verify_library(db, size, target):
    require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
            and not db.execute("PRAGMA foreign_key_check").fetchall(), "scaled library integrity failed")
    require(db.execute("SELECT count(*) FROM matches").fetchone() == (size,)
            and db.execute("SELECT count(*) FROM notes").fetchone() == (size,)
            and db.execute("SELECT digest, path FROM matches WHERE digest=?", (target[0],)).fetchall() == [target]
            and db.execute("""SELECT count(DISTINCT m.digest) FROM matches m JOIN notes n USING(digest)
                WHERE m.favorite=1 AND m.tick=1000 AND m.player='42' AND m.reviewed=m.rowid
                AND n.tick=900 AND n.player='42' AND n.round_no=1 AND n.body='Check the rotation'""").fetchone() == (size,),
            "cached relink changed library data or lost a bookmark")


def library_sample(report, trace, demo_bytes):
    validate_profile(report)
    counts = validate_trace(trace)
    a, sql = report["import_summary"], report["sqlite"]
    require(report["mode"] == "import" and a["demo_count"] == a["cached_count"] == 1
            and counts["cache_restore"] == 1 and not counts["bh_parse"] and not counts["bhc_write"]
            and a["total_input_bytes"] == demo_bytes and not a["fallback_sequential_count"]
            and not a["worker_restarts"] and not sql.get("busy_failures") and not sql["busy_retries"],
            "expected one cached import without retries")
    validate_startup(trace, a)
    validate_storage(trace, sql)
    check_distribution([round(e["dur"] * 1000) for e in trace["traceEvents"] if e["name"] == "cache_restore"],
                       a["cache_restore_ns"])
    require(sql["commit_count"] == 1 and sql["commit_max_ns"] > 0 and sql["catalog_load_ns"] > 0
            and a["sqlite_commit_ns"]["p50_ns"] == sql["commit_max_ns"], "missing library write measurement")
    [update] = [round(e["dur"] * 1000) for e in trace["traceEvents"] if e["name"] == "catalog_update"]
    return {"library_open_ns": a["library_open_ns"], "catalog_update_ns": update}


def library_medians(report, workload):
    fields(report, "workload samples")
    fields(report["workload"], "version matches bookmarks demo_bytes cpu_cores task_threads cpu_model")
    numeric(report["workload"], "version matches bookmarks demo_bytes cpu_cores task_threads")
    require(report["workload"] == workload, "library workload mismatch")
    rows = report["samples"]
    require(isinstance(rows, list) and len(rows) == LIBRARY_TRIALS, "missing library trials")
    keys = " ".join(LIBRARY_FLOORS_NS)
    for row in rows:
        fields(row, keys)
        numeric(row, keys)
        require(all(row.values()), "missing library timing")
    return {key: statistics.median(row[key] for row in rows) for key in LIBRARY_FLOORS_NS}


def compare_library(current, baseline=None):
    workload = current["workload"]
    medians = library_medians(current, workload)
    prior = library_medians(baseline, workload) if baseline is not None else None
    passed = True
    for key, value in medians.items():
        line = f"Library {workload['matches']}  {key} median {value / 1e6:.3f} ms"
        if prior:
            limit = prior[key] + max(prior[key] // 5, LIBRARY_FLOORS_NS[key])
            line += f"  limit {limit / 1e6:.3f} ms"
            if value > limit:
                line += "  REGRESSION"
                passed = False
        print(line)
    return passed


def measure_library(opts, root, size):
    name = f"library-{size}.json"
    baseline = None
    if opts.compare:
        path = opts.compare / name
        require(path.is_file() and path.stat().st_size <= 4096, "missing or oversized library baseline, record again")
        baseline = decode(path.read_bytes())
        require(isinstance(baseline, dict), "invalid library baseline")
    home = root / f"library-{size}"
    env = dict(os.environ, DEADEYE_HOME=str(home))
    command = [opts.binary, "--import", opts.demo, "--profile-json"]
    seed = subprocess.run(command, capture_output=True, timeout=180, env=env)
    check_result(seed, False)
    report = decode(seed.stdout)
    validate_profile(report)
    workload = dict(version=1, matches=size, bookmarks=size, demo_bytes=opts.demo.stat().st_size,
                    cpu_cores=report["cpu_cores"], task_threads=report["task_threads"], cpu_model=report["cpu_model"])
    db_path = (home / "library.sqlite3").as_uri() + "?mode=rw"
    with closing(sqlite3.connect(db_path, uri=True)) as db, db:
        target = seed_library(db, size)
    samples = []
    for i in range(LIBRARY_TRIALS + 1):
        # Make every sample do a real write, not an unchanged duplicate.
        with closing(sqlite3.connect(db_path, uri=True)) as db, db:
            db.execute("UPDATE matches SET path='before-relink.dem' WHERE digest=?", (target[0],))
        trace = root / f"library-{size}-{i}.trace.json"
        proc = subprocess.run(command + ["--trace", trace], capture_output=True, timeout=180, env=env)
        check_result(proc, False)
        sample = library_sample(decode(proc.stdout), decode(trace.read_bytes()), workload["demo_bytes"])
        with closing(sqlite3.connect(db_path, uri=True)) as db:
            verify_library(db, size, target)
        if i:
            samples.append(sample)
    current = {"workload": workload, "samples": samples}
    passed = compare_library(current, baseline)
    if opts.output:
        (opts.output / name).write_text(json.dumps(current, indent=2) + "\n")
    return passed


def trial(opts, binary, home, label, mode, camera, scale, baseline=None, inputs=None):
    args = [str(binary), "--profile-json", "--no-restore"]
    if mode == "import":
        args += ["--import", str(opts.corpus)]
    else:
        args += ["--width", "1440", "--height", "900", "--player", "1", "--death", "1"]
        args += ["--pace" if mode == "pace" else "--benchmark", str(replay_samples(mode, opts.soak))]
        args += ["--page", "radar"] if camera == "radar" else ["--page", "world", "--camera", camera, "--quality", "high"]
        if scale == 2:
            args += ["--retina"]
    with tempfile.TemporaryDirectory() as private:
        root = Path(private)
        data = root / "library" if mode == "import" else home
        trace = root / "trace.json"
        command = args + ["--trace", str(trace)]
        if baseline:
            command += ["--compare-baseline", str(baseline)]
        proc = subprocess.run(command, capture_output=True, timeout=180,
                              env=dict(os.environ, DEADEYE_HOME=str(data)))
        if mode == "pace" and proc.returncode == 7 and proc.stdout:
            fail_interrupted(proc, trace, opts, label)
        failures = check_result(proc, bool(baseline))
        report = decode(proc.stdout)
        events = decode(trace.read_bytes())
        validate_run(report, events, mode, camera, scale, opts.demo.stat().st_size, data, opts.soak, inputs)
        return report, events, proc.stdout, failures


def measure(opts, home, label, mode, camera="", scale=1):
    print(f"{label} ", end="", flush=True)
    baseline = opts.compare / (label + ".json") if opts.compare else None
    if baseline:
        require(baseline.is_file() and baseline.stat().st_size <= 1_048_576, "missing or oversized baseline")
        validate_profile(decode(baseline.read_bytes()))
    inputs = corpus_files(opts.corpus) if mode == "import" else None
    runs, failed = [], collections.Counter()
    for i in range(4):
        report, events, raw, failures = trial(opts, opts.binary, home, label, mode, camera, scale,
                                               baseline if i else None, inputs)
        failed.update(failures)
        if i:
            runs.append(report)
            if opts.output:
                (opts.output / f"{label}.{i}.json").write_bytes(raw)
                (opts.output / f"{label}.{i}.trace.json").write_text(json.dumps(events, separators=(",", ":")))
    summary = median_profile(runs)
    if opts.output:
        (opts.output / (label + ".json")).write_text(json.dumps(summary, separators=(",", ":")) + "\n")
    within = describe(summary, runs, opts.target_profile)
    if not within:
        print("  Absolute target missed.")
    for key, count in sorted(failed.items()):
        print(f"  {key} exceeded the baseline limit in {count}/3 runs.")
    return (not opts.require_targets or within) and all(count < 2 for count in failed.values())


def seed_replay(opts, home):
    proc = subprocess.run([opts.binary, "--import", opts.demo, "--profile-json"], timeout=180,
                          env=dict(os.environ, DEADEYE_HOME=str(home)), capture_output=True)
    check_result(proc, False)
    validate_profile(decode(proc.stdout))


REPLAY_VIEWS = {f"{camera}-{suffix}": (mode, camera, scale)
                for camera in ("radar", "follow", "eyes")
                for suffix, mode, scale in (("1x", "benchmark", 1), ("2x", "benchmark", 2), ("live", "pace", 1))}


def replay_metrics(report):
    f = report["frame_summary"]
    metrics = {"peak_rss_bytes": report["peak_rss_bytes"], "frame.first_frame_ns": f["first_frame_ns"]}
    if report["mode"] == "pace":
        metrics["frame.playback_ready_ns"] = f["playback_ready_ns"]
        names = ("frame_interval_ns", "work_ns")
    else:
        names = ("seek_submit_ns", "seek_complete_ns", "playback_submit_ns", "playback_complete_ns")
    metrics.update(("frame." + name, f[name]["p95_ns"]) for name in names)
    require(all(metrics.values()), "missing replay measurement")
    metrics["frame.seek_hitches"] = f["seek_hitches"]
    metrics["frame.playback_hitches"] = f["hitch_count"] - f["seek_hitches"]
    for phase in ("seek", "playback"):
        for unit in ("allocs", "bytes"):
            metrics[f"frame.{phase}_{unit}"] = f[phase + "_heap"]["total_" + unit]
    return metrics


def replay_regressions(before, after):
    # Mirror telemetry.compare_baseline so candidate-first pairs can be scored
    # in the same direction. Check this against the app on every second run.
    def limit(key, value):
        if key == "peak_rss_bytes":
            return value + value // 20
        return value + value // 10 if key.endswith("_ns") else value
    return {key for key, value in before.items() if after[key] > limit(key, value)}


def pair_replay(opts, root):
    require(opts.pairs >= 4 and opts.pairs % 2 == 0, "use an even --pairs count of at least 4")
    require(not opts.output and not opts.require_targets, "paired replay only reports relative aggregates")
    reference = opts.pair_replay.resolve()
    require(reference.is_file() and os.access(reference, os.X_OK), "expected an executable reference")
    home = root / "replay"
    seed_replay(opts, home)
    baseline = root / "first.json"
    workload = None
    samples = collections.defaultdict(list)
    counts = collections.Counter()
    for i in range(opts.pairs + 1):
        reverse = i > 0 and i % 2 == 0
        order = (opts.binary, reference) if reverse else (reference, opts.binary)
        pair = []
        for binary in order:
            report, _, raw, failures = trial(opts, binary, home, opts.view, *REPLAY_VIEWS[opts.view],
                                             baseline if pair else None)
            # trial() already rejects missing live periods. Older offscreen builds
            # omitted the zero period. Keep the original baseline bytes for the app.
            replay = {"target_period_ns": 0, **report["replay"]}
            current = (replay, report["frame_summary"]["excluded_seeks"],
                       report["import_summary"]["cached_count"], report["task_threads"])
            require(workload is None or current == workload, "paired replay workload changed")
            workload = current
            if not pair:
                baseline.write_bytes(raw)
            pair.append(replay_metrics(report))
        require(failures == replay_regressions(*pair), "replay comparison disagrees with application")
        if i:  # omit both warmups
            before, after = reversed(pair) if reverse else pair
            counts.update(replay_regressions(before, after))
            for key in before:
                samples[key].append((before[key], after[key]))
    print(f"{opts.view} paired medians (reference, candidate), pairs over limit")
    for key, values in samples.items():
        old, new = map(statistics.median, zip(*values))
        print(f"  {key} {old:g} {new:g} {counts[key]}/{opts.pairs}")
    require(all(count * 2 <= opts.pairs for count in counts.values()), "paired replay regression")


def main():
    parser = argparse.ArgumentParser(prog="scripts/perf-gate.sh", description=__doc__)
    parser.add_argument("binary", type=Path, help=argparse.SUPPRESS)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--record", type=Path, metavar="NEW_DIR", help="write an independent baseline")
    mode.add_argument("--compare", type=Path, metavar="DIR", help="compare to an existing baseline")
    mode.add_argument("--control-import", action="store_true",
                      help="run same-binary CPU-service-matched import control pairs")
    mode.add_argument("--alternate-import", type=Path, metavar="CANDIDATE_BIN",
                      help="run alternating baseline/candidate CPU-service-matched import pairs")
    mode.add_argument("--pair-replay", type=Path, metavar="REFERENCE_EXE",
                      help="diagnose one replay view with alternating reference and candidate runs")
    parser.add_argument("--view", choices=tuple(REPLAY_VIEWS), help="required for --pair-replay")
    parser.add_argument("--output", type=Path, metavar="NEW_DIR", help="also retain the comparison profiles and traces")
    parser.add_argument("--require-targets", action="store_true", help="also fail absolute speed or hitch targets")
    parser.add_argument("--target-profile", choices=tuple(TARGET_PROFILES), default="baseline",
                        help="import target profile (baseline or target-11gbs)")
    parser.add_argument("--library-only", action="store_true", help="only measure opening and updating populated libraries")
    parser.add_argument("--soak", action="store_true", help="run 600 seeks, 600 playback steps and 600 live tick advances per view")
    parser.add_argument("--pairs", type=int, default=3, help="alternating pairs (import default 3, replay requires even count >=4)")
    parser.add_argument("--workload-id", choices=_WORKLOAD_IDS, default="import_batch",
                        help="anonymized workload identifier for comparison reports")
    parser.add_argument("--cpu-match-tol", type=float, default=DEFAULT_CPU_MATCH_TOL,
                        help="relative effective-cores match tolerance (default: 0.05)")
    parser.add_argument("--gap-threshold", type=float, default=DEFAULT_GAP_THRESHOLD,
                        help="slowdown gap fraction flagged in matched pairs (default: 0.25)")
    parser.add_argument("--cpu-time-threshold", type=float, default=DEFAULT_CPU_TIME_THRESHOLD,
                        help="CPU time increase fraction flagged in matched pairs (default: 0.10)")
    parser.add_argument("--page-in-threshold", type=int, default=DEFAULT_PAGE_IN_THRESHOLD,
                        help="major page fault threshold separating low vs high residency (default: 64)")
    parser.add_argument("--min-matched-pairs", type=int, default=DEFAULT_MIN_MATCHED_PAIRS,
                        help="minimum matched low-page-in pairs required to avoid INCONCLUSIVE (default: 3)")
    parser.add_argument("corpus", type=Path, help="known-good folder of distinct demos")
    parser.add_argument("demo", type=Path, help="one demo with radar, High 3D pack and a first-player death")
    opts = parser.parse_args()
    require(opts.corpus.is_dir() and opts.demo.is_file(), "expected a corpus directory and a replay file")
    require(not (opts.record and opts.output), "--record already stores the trial files")
    require(opts.pairs >= 1, "--pairs must be at least 1")
    require(not opts.library_only or ((opts.record or opts.compare) and not opts.soak and not opts.require_targets),
            "--library-only requires record or compare without replay or absolute targets")
    require(bool(opts.view) == bool(opts.pair_replay), "use --view and --pair-replay together")
    if opts.pair_replay:
        with tempfile.TemporaryDirectory() as d:
            pair_replay(opts, Path(d))
        return
    opts.output = opts.record or opts.output
    if opts.output:
        require(not opts.output.exists(), "choose a fresh output directory")
        opts.output.mkdir(mode=0o700, parents=True)
    if opts.control_import:
        run_import_comparison(opts, "same_binary_control", opts.binary)
        return
    if opts.alternate_import:
        run_import_comparison(opts, "alternating_revision", opts.alternate_import)
        return
    with tempfile.TemporaryDirectory() as d:
        ok = True
        for size in LIBRARY_SIZES:
            ok &= measure_library(opts, Path(d), size)
        if opts.library_only:
            if not ok:
                raise GateFailure("library regression")
            return
        home = Path(d) / "replay"
        ok &= measure(opts, home, "import", "import")
        seed_replay(opts, home)
        for label, view in REPLAY_VIEWS.items():
            ok &= measure(opts, home, label, *view)
    if not ok:
        raise GateFailure("regression or required target missed")
    print("Recorded a baseline." if opts.record else "No median regressions against the saved baseline.")


if __name__ == "__main__":
    try:
        main()
    except GateFailure as exc:
        sys.exit("Performance gate failed. " + str(exc))
    except (OSError, ValueError, ArithmeticError, KeyError, TypeError, AttributeError, IndexError,
            RecursionError, sqlite3.Error, subprocess.SubprocessError):
        sys.exit("Performance gate failed. Check the input files, telemetry schema and runtime environment.")
