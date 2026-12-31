"""Unit tests for Deadeye perf_gate CPU-service comparisons, camera-cut guards, targets, and scrubbing."""
import contextlib
import io
import json
import sqlite3
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import perf_gate  # noqa: E402


def _lat(p50=1_000, p95=None, p99=None, mx=None, count=1):
    p95 = p50 if p95 is None else p95
    p99 = p95 if p99 is None else p99
    mx = p99 if mx is None else mx
    return {"count": count, "p50_ns": p50, "p95_ns": p95, "p99_ns": p99, "max_ns": mx}


def _zero_heap():
    return {
        "samples": 0,
        "allocating_samples": 0,
        "total_allocs": 0,
        "total_bytes": 0,
        "max_allocs": 0,
        "max_bytes": 0,
    }


def _base_profile(mode="import"):
    import_summary = {
        "active_lanes": 4,
        "max_child_threads": 4,
        "total_child_cpu_ns": 2_000_000_000,
        "demo_count": 2,
        "cached_count": 0,
        "fallback_sequential_count": 0,
        "sequential_scan_count": 0,
        "round_retry_count": 0,
        "total_discarded_parse_ns": 0,
        "wall_ns": 230_000_000,
        "startup_ns": 1_000_000,
        "library_open_ns": 500_000,
        "entry_to_ready_ns": 231_000_000,
        "total_input_bytes": 2_273_512_946,
        "total_decompressed_bytes": 3_000_000_000,
        "total_bhc_bytes": 200_000_000,
        "total_stage_bytes": 100_000_000,
        "worker_restarts": 0,
        "max_mapped_rss_bytes": 400_000_000,
        "max_parse_peak_rss_bytes": 450_000_000,
        "max_parse_rss_bytes": 440_000_000,
        "max_encode_peak_rss_bytes": 420_000_000,
        "total_parse_allocs": 1000,
        "total_encode_allocs": 500,
        "worker_segment_count": 8,
        "zero_duration_segment_count": 0,
        "total_segment_heap_allocs": 100,
        "total_segment_heap_bytes": 10_000,
        "max_child_peak_rss_bytes": 476 * 2**20,
        "wall_throughput_gb_s": 2_273_512_946 / 230_000_000,
        "per_demo_import_gb_s": 2_273_512_946 / 400_000_000,
        "bh_parse_gb_s": 2_273_512_946 / 150_000_000,
        "import_wrapper_tax": 1.538,
        "bhc_amplification": 200_000_000 / 2_273_512_946,
        "straggler_ratio_max": 1.1,
        "schema_cache_hits": 1,
        "schema_cache_misses": 1,
        "max_worker_count": 4,
        "total_entity_updates": 1000,
        "total_fast_skips_limit0": 500,
        "peak_scratch_bytes": 1_000_000,
    }
    for key in perf_gate.IMPORT_TIMES.split():
        import_summary[key] = _lat(100_000_000 if key == "bh_parse_ns" else 1_000_000, count=2)
    import_summary["child_cpu_ns"] = _lat(1_000_000_000, count=2)

    frame_summary = {
        "peak_vram_mib": 0,
        "hiz_tested": 0,
        "hiz_culled": 0,
        "hiz_culled_pct": 0,
        "seek_hitches": 0,
        "frames_recorded": 0,
        "dropped_frames": 0,
        "hitch_count": 0,
        "first_frame_ns": 0,
        "playback_ready_ns": 0,
        "tick_advances": 0,
        "excluded_seeks": 0,
        "camera_subject_changes": 0,
        "hitches": [],
        "seek_heap": _zero_heap(),
        "playback_heap": _zero_heap(),
    }
    for key in perf_gate.FRAME_TIMES.split():
        frame_summary[key] = _lat(0, count=0)

    return {
        "schema_version": 2,
        "bloodhound_rev": "a" * 40,
        "mode": mode,
        "cpu_model": "Apple M5 Max",
        "cpu_cores": 18,
        "task_threads": 16,
        "peak_rss_bytes": 480 * 2**20,
        "import_summary": import_summary,
        "sqlite": {
            "wal_bytes": 4096,
            "catalog_load_ns": 10_000,
            "commit_count": 1,
            "commit_p50_ns": 20_000,
            "commit_p95_ns": 20_000,
            "commit_max_ns": 20_000,
            "busy_retries": 0,
        },
        "duckdb_queries": [],
        "frame_summary": frame_summary,
        "replay": {
            "view": "",
            "renderer": "",
            "camera": "",
            "quality": "",
            "width_px": 0,
            "height_px": 0,
            "recording_bytes": 0,
            "samples": 0,
            "layers": 0,
            "xray": False,
            "hud": False,
            "during_import": False,
        },
    }


def _import_sample(
    arm,
    pair_index,
    *,
    wall_ns=230_000_000,
    decode_p50_ns=100_000_000,
    decode_p95_ns=105_000_000,
    proc_wall_ns=250_000_000,
    proc_cpu_ns=2_500_000_000,
    page_ins=4,
    child_cpu_ns=2_000_000_000,
    rss_bytes=480 * 2**20,
    child_rss_bytes=476 * 2**20,
    active_lanes=4,
    max_child_threads=4,
    demo_count=2,
    fallback_count=0,
    include_rusage=True,
):
    report = _base_profile("import")
    a = report["import_summary"]
    a["wall_ns"] = wall_ns
    a["entry_to_ready_ns"] = wall_ns + 1_000_000
    a["total_child_cpu_ns"] = child_cpu_ns
    a["child_cpu_ns"] = _lat(child_cpu_ns // demo_count, count=demo_count)
    a["bh_parse_ns"] = _lat(decode_p50_ns, p95=max(decode_p50_ns, decode_p95_ns), count=demo_count)
    a["total_import_ns"] = _lat(wall_ns, p95=wall_ns, count=demo_count)
    a["wall_throughput_gb_s"] = a["total_input_bytes"] / wall_ns
    a["max_child_peak_rss_bytes"] = child_rss_bytes
    a["active_lanes"] = active_lanes
    a["max_child_threads"] = max_child_threads
    a["demo_count"] = demo_count
    a["fallback_sequential_count"] = fallback_count
    report["peak_rss_bytes"] = rss_bytes
    ru = None
    if include_rusage:
        ru = {
            "user_cpu_ns": proc_cpu_ns * 9 // 10 if proc_cpu_ns is not None else None,
            "sys_cpu_ns": proc_cpu_ns - (proc_cpu_ns * 9 // 10) if proc_cpu_ns is not None else None,
            "cpu_time_ns": proc_cpu_ns,
            "page_ins": page_ins,
            "minor_faults": 100,
        }
    return perf_gate.build_import_sample(
        report,
        arm=arm,
        pair_index=pair_index,
        process_wall_ns=proc_wall_ns if include_rusage else None,
        rusage_delta=ru,
    )


def _replay_fixture(mode="pace", camera="eyes", soak=True, camera_subject_changes=1, frame_gap_ns=100_000):
    """Build a self-consistent replay profile and Chrome trace matching validate_run."""
    requested = perf_gate.replay_samples(mode, soak)
    is_radar = camera == "radar"
    is_offline = mode == "benchmark"
    scale = 1
    demo_size = 123_456
    report = _base_profile(mode)
    a = report["import_summary"]
    a["demo_count"] = 0
    a["wall_ns"] = 0
    a["total_input_bytes"] = 0
    a["wall_throughput_gb_s"] = 0

    report["replay"] = {
        "view": "radar" if is_radar else "world",
        "renderer": "radar" if is_radar else "pack",
        "camera": "" if is_radar else camera,
        "quality": "" if is_radar else "high",
        "width_px": 1440 * scale,
        "height_px": 900 * scale,
        "recording_bytes": demo_size,
        "samples": requested,
        "target_period_ns": 0 if is_offline else 16_666_666,
        "layers": 0,
        "xray": False,
        "hud": False,
        "during_import": False,
    }

    events = []

    def meta(tid):
        events.append({
            "name": "thread_name" if tid else "process_name",
            "ph": "M",
            "pid": 1,
            "tid": tid,
            "args": {"name": perf_gate.lane_label(tid)},
        })

    def span(name, cat, tid, start_ns, dur_ns, args=None):
        ev = {
            "name": name,
            "cat": cat,
            "ph": "X",
            "pid": 1,
            "tid": tid,
            "ts": start_ns / 1000.0,
            "dur": dur_ns / 1000.0,
        }
        if args is not None:
            ev["args"] = args
        events.append(ev)

    used_tids = {0, 2, 200, 210, 211, 212, 213, 214, 215, 216}
    if is_offline:
        used_tids.add(201)
        used_tids.add(203)
    if not is_radar:
        used_tids.add(202)
    for tid in sorted(used_tids):
        meta(tid)

    # Startup sequence (in ns; trace stores us).
    first_ns = 20_000_000
    span("first_frame", "playback", 210, 0, first_ns)
    span("library_open", "storage", 2, 100_000, 900_000)
    span("window_open", "ui", 210, 1_000_000, 2_000_000)
    span("logo_load", "ui", 214, 1_500_000, 500_000)
    span("badges_load", "ui", 215, 1_500_000, 500_000)
    span("banners_load", "ui", 216, 1_500_000, 500_000)
    span("artwork_upload", "ui", 210, 3_000_000, 1_000_000)
    span("review_load", "host", 211, 1_000_000, 9_000_000)
    span("bhc_verify", "storage", 211, 1_000_000, 1_000_000)
    span("bhc_decode", "bloodhound", 211, 2_000_000, 2_000_000)
    span("review_index", "host", 211, 4_000_000, 2_000_000)
    span("radar_load", "host", 212, 2_000_000, 1_000_000)
    span("spatial_load", "host", 213, 2_000_000, 1_000_000)
    span("map_validate", "host", 211, 6_000_000, 2_000_000)
    span("review_install", "ui", 210, 10_000_000, 2_000_000)
    if not is_radar:
        span("world_prepare", "gpu", 210, 12_000_000, 4_000_000)

    ready_ns = 0 if is_offline else first_ns
    t = max(first_ns, ready_ns)
    frame_dur = 2_000_000
    phase_durs = (
        ("event_pump", "ui", 0 if is_offline else 100_000),
        ("world_encode", "gpu", 0 if is_radar else 500_000),
        ("world_wait", "gpu", 0 if (is_radar or is_offline) else 200_000),
        ("ui_layout", "ui", 200_000),
        ("gpu_encode", "gpu", 300_000),
        ("gpu_complete", "gpu", 200_000),
    )

    def emit_frame_group(name, lane, count, start_t):
        cur = start_t
        submits, completes, intervals = [], [], []
        phase_times = {k: [] for k in (
            "event_pump", "tick_resolve", "world_encode", "scene_prepare",
            "world_wait", "ui_layout", "gpu_encode", "gpu_complete",
        )}
        gpu_times = {"gpu_device_ns": [], "ui_device_ns": [], "readback_device_ns": [], "after_readback_ns": []}
        cpu_times, fog_times, smoke_times = [], [], []
        hiz_tested_vals, hiz_culled_vals, vram_vals, dropped_vals = [], [], [], []
        last_end = 0 if is_offline else ready_ns
        for _ in range(count):
            at = cur
            actual = {k: 0 for k in phase_times}
            world_enc_start = None
            gpu_enc_start = None
            for pname, cat, dur in phase_durs:
                if dur > 0:
                    if pname == "world_encode":
                        world_enc_start = at
                    if pname == "gpu_encode":
                        gpu_enc_start = at
                    span(pname, cat, lane, at, dur)
                    actual[pname] = dur
                    at += dur
            total = at - cur
            # Fill remaining frame time with tick_resolve so frame duration partitions cleanly.
            pad = frame_dur - total
            if pad > 0:
                # Place tick_resolve right after event_pump (rebuild order).
                raise AssertionError("pad unexpected")
            cpu_ns = total
            fog_ns = 0 if is_radar else 12_000
            smoke_ns = 0 if is_radar else 8_000
            vram_mib = 256
            rss_mib = 512
            dropped = 0
            frame_args = {
                "heap_allocs": 0,
                "heap_bytes": 0,
                "thread_cpu_ns": cpu_ns,
                "fog_of_war_ns": fog_ns,
                "smoke_sim_ns": smoke_ns,
                "rss_mib": rss_mib,
                "vram_mib": vram_mib,
                "dropped_frames": dropped,
            }
            tested = 0 if is_radar else 100
            culled = 0 if is_radar else 40
            if not is_radar:
                frame_args["hiz_tested"] = tested
                frame_args["hiz_culled"] = culled
            span(name, "playback", lane, cur, total, frame_args)
            if name == "frame":
                cpu_times.append(cpu_ns)
                fog_times.append(fog_ns)
                smoke_times.append(smoke_ns)
                hiz_tested_vals.append(tested)
                hiz_culled_vals.append(culled)
                vram_vals.append(vram_mib)
                dropped_vals.append(dropped)
            if not is_radar:
                span("world_device", "gpu", 202, world_enc_start, 200_000)
                gpu_times["gpu_device_ns"].append(200_000)
            if is_offline:
                span("ui_device", "gpu", 203, gpu_enc_start, 150_000)
                span("readback_device", "gpu", 203, gpu_enc_start + 150_000, 100_000)
                gpu_times["ui_device_ns"].append(150_000)
                gpu_times["readback_device_ns"].append(100_000)
                gpu_times["after_readback_ns"].append(at - (gpu_enc_start + 250_000))
            submits.append(total - actual["gpu_complete"])
            completes.append(total)
            for k, v in actual.items():
                phase_times[k].append(v)
            if name == "frame":
                end_t = cur + total
                if last_end:
                    intervals.append(end_t - last_end)
                last_end = end_t
            cur += total + (frame_gap_ns if name == "frame" else 50_000)
        counters = {
            "cpu_times": cpu_times,
            "fog_times": fog_times,
            "smoke_times": smoke_times,
            "hiz_tested": sum(hiz_tested_vals),
            "hiz_culled": sum(hiz_culled_vals),
            "peak_vram_mib": max(vram_vals, default=0),
            "dropped_frames": sum(dropped_vals),
        }
        return cur, submits, completes, intervals, phase_times, gpu_times, counters

    # Adjust frame_dur to match exact sum of phase_durs.
    frame_dur = sum(d for _, _, d in phase_durs)
    if is_offline:
        t, s_sub, s_cmp, _, _, _, _ = emit_frame_group("seek", 201, requested, t)
    else:
        s_sub, s_cmp = [], []
    t, p_sub, p_cmp, intervals, p_phases, gpu_times, p_counters = emit_frame_group("frame", 200, requested, t)

    def dist(vals):
        if not vals:
            return _lat(0, count=0)
        vs = sorted(vals)
        n = len(vs)
        return {
            "count": n,
            "p50_ns": vs[(50 * n - 1) // 100],
            "p95_ns": vs[(95 * n - 1) // 100],
            "p99_ns": vs[(99 * n - 1) // 100],
            "max_ns": vs[-1],
        }

    f = report["frame_summary"]
    f["peak_vram_mib"] = p_counters["peak_vram_mib"]
    f["hiz_tested"] = p_counters["hiz_tested"]
    f["hiz_culled"] = p_counters["hiz_culled"]
    f["hiz_culled_pct"] = (100 * p_counters["hiz_culled"] // p_counters["hiz_tested"]) if p_counters["hiz_tested"] else 0
    f["dropped_frames"] = p_counters["dropped_frames"]
    f["frames_recorded"] = requested
    f["first_frame_ns"] = first_ns
    f["playback_ready_ns"] = ready_ns
    f["tick_advances"] = 0 if is_offline else requested
    f["camera_subject_changes"] = camera_subject_changes
    f["wall_ns"] = dist(p_cmp)
    f["work_ns"] = dist(p_counters["cpu_times"])
    f["fog_of_war_ns"] = dist(p_counters["fog_times"])
    f["smoke_sim_ns"] = dist(p_counters["smoke_times"])
    f["frame_interval_ns"] = dist(intervals)
    if is_offline:
        f["seek_submit_ns"] = dist(s_sub)
        f["seek_complete_ns"] = dist(s_cmp)
        f["playback_submit_ns"] = dist(p_sub)
        f["playback_complete_ns"] = dist(p_cmp)
    for k, vals in p_phases.items():
        f[k + "_ns"] = dist(vals)
    for k, vals in gpu_times.items():
        f[k] = dist(vals)
    f["playback_heap"] = {
        "samples": requested,
        "allocating_samples": 0,
        "total_allocs": 0,
        "total_bytes": 0,
        "max_allocs": 0,
        "max_bytes": 0,
    }
    f["seek_heap"] = {
        "samples": requested if is_offline else 0,
        "allocating_samples": 0,
        "total_allocs": 0,
        "total_bytes": 0,
        "max_allocs": 0,
        "max_bytes": 0,
    }
    trace = {"displayTimeUnit": "ms", "traceEvents": events}
    return report, trace, demo_size


class CpuServiceComparisonTests(unittest.TestCase):
    def test_same_binary_control_passes_with_contention_preserved_in_raw(self):
        pairs = []
        # Three quiet, CPU-matched low-page-in pairs with no gap.
        for i in range(3):
            b = _import_sample("control_a", i, wall_ns=230_000_000, decode_p50_ns=100_000_000,
                               proc_wall_ns=250_000_000, proc_cpu_ns=2_500_000_000, page_ins=2)
            c = _import_sample("control_b", i, wall_ns=232_000_000, decode_p50_ns=101_000_000,
                               proc_wall_ns=252_000_000, proc_cpu_ns=2_500_000_000, page_ins=3)
            pairs.append((b, c))
        # Fourth pair: injected CPU pressure lowers effective cores dramatically and causes raw slowdown.
        b_load = _import_sample("control_a", 3, wall_ns=230_000_000, decode_p50_ns=100_000_000,
                                proc_wall_ns=250_000_000, proc_cpu_ns=2_500_000_000, page_ins=2)
        c_load = _import_sample("control_b", 3, wall_ns=390_000_000, decode_p50_ns=160_000_000,
                                proc_wall_ns=420_000_000, proc_cpu_ns=2_500_000_000, page_ins=5)
        pairs.append((b_load, c_load))

        result = perf_gate.compare_import_pairs(
            pairs, mode="same_binary_control", workload_id="import_resident"
        )
        self.assertEqual(result["raw_verdict"], "FAIL")
        self.assertEqual(result["cpu_matched_verdict"], "PASS")
        self.assertEqual(result["verdict"], "PASS")
        self.assertEqual(result["verdict_reason"], "control_matched_clean_contention_observed")
        self.assertEqual(result["raw_summary"]["raw_failure_count"], 1)
        self.assertIn("import.wall_ns", result["raw_summary"]["raw_failed_metrics"])
        self.assertEqual(len(result["raw_summary"]["raw_regressions"]), 1)
        low = result["residency_buckets"]["low_page_in"]
        self.assertEqual(low["pair_count"], 4)
        self.assertEqual(low["matched_pair_count"], 3)
        self.assertEqual(low["excluded_counts"], {"cpu_service_mismatch": 1})
        self.assertEqual(low["gaps_over_threshold_count"], 0)
        unmatched = next(p for p in low["pairs"] if p["pair_index"] == 3)
        self.assertFalse(unmatched["cpu_matched"])
        self.assertEqual(unmatched["inferred_cause"], "inferred_cpu_service_shift")
        self.assertTrue(unmatched["raw_failed"])

    def test_same_binary_control_flags_unexplained_matched_gap(self):
        pairs = []
        for i in range(3):
            b = _import_sample("control_a", i, wall_ns=230_000_000, decode_p50_ns=100_000_000,
                               proc_wall_ns=250_000_000, proc_cpu_ns=2_500_000_000, page_ins=1)
            c = _import_sample("control_b", i, wall_ns=300_000_000 if i == 2 else 230_000_000,
                               decode_p50_ns=130_000_000 if i == 2 else 100_000_000,
                               proc_wall_ns=320_000_000 if i == 2 else 250_000_000,
                               proc_cpu_ns=3_200_000_000 if i == 2 else 2_500_000_000,
                               page_ins=2)
            pairs.append((b, c))
        result = perf_gate.compare_import_pairs(
            pairs, mode="same_binary_control", workload_id="import_full_corpus"
        )
        self.assertEqual(result["cpu_matched_verdict"], "INVESTIGATE")
        self.assertEqual(result["verdict"], "INVESTIGATE")
        low = result["residency_buckets"]["low_page_in"]
        self.assertEqual(low["gaps_over_threshold_count"], 1)
        self.assertGreaterEqual(low["largest_unexplained_gap_pct"], 25.0)

    def test_alternating_revision_never_hides_raw_regression(self):
        pairs = []
        for i in range(3):
            pairs.append((
                _import_sample("baseline", i, wall_ns=230_000_000, proc_wall_ns=250_000_000,
                               proc_cpu_ns=2_500_000_000, page_ins=0),
                _import_sample("candidate", i, wall_ns=231_000_000, proc_wall_ns=251_000_000,
                               proc_cpu_ns=2_510_000_000, page_ins=1),
            ))
        # One unmatched high-latency raw failure.
        pairs.append((
            _import_sample("baseline", 3, wall_ns=230_000_000, proc_wall_ns=250_000_000,
                           proc_cpu_ns=2_500_000_000, page_ins=0),
            _import_sample("candidate", 3, wall_ns=390_000_000, proc_wall_ns=420_000_000,
                           proc_cpu_ns=2_500_000_000, page_ins=1),
        ))
        result = perf_gate.compare_import_pairs(pairs, mode="alternating_revision")
        self.assertEqual(result["raw_verdict"], "FAIL")
        self.assertEqual(result["cpu_matched_verdict"], "PASS")
        self.assertEqual(result["verdict"], "INVESTIGATE")
        self.assertEqual(result["verdict_reason"], "raw_regression_observed_under_contention")

    def test_alternating_revision_detects_extra_cpu_work_regression(self):
        pairs = [
            (
                _import_sample("baseline", i, wall_ns=200_000_000, decode_p50_ns=100_000_000,
                               proc_wall_ns=220_000_000, proc_cpu_ns=2_200_000_000, page_ins=2),
                _import_sample("candidate", i, wall_ns=230_000_000, decode_p50_ns=115_000_000,
                               proc_wall_ns=253_000_000, proc_cpu_ns=2_530_000_000, page_ins=2),
            )
            for i in range(3)
        ]
        result = perf_gate.compare_import_pairs(pairs, mode="alternating_revision")
        self.assertEqual(result["cpu_matched_verdict"], "INVESTIGATE")
        self.assertEqual(result["verdict"], "INVESTIGATE")
        self.assertEqual(result["verdict_reason"], "cpu_time_regression_with_matched_service")
        entry = result["residency_buckets"]["low_page_in"]["pairs"][0]
        self.assertTrue(entry["cpu_matched"])
        self.assertEqual(entry["inferred_cause"], "inferred_extra_work_regression")

    def test_matched_raw_failure_not_labeled_no_regression(self):
        pairs = [
            (
                _import_sample("baseline", i, wall_ns=200_000_000, decode_p50_ns=100_000_000,
                               proc_wall_ns=220_000_000, proc_cpu_ns=2_200_000_000,
                               page_ins=2, rss_bytes=400 * 2**20),
                _import_sample("candidate", i, wall_ns=200_000_000, decode_p50_ns=100_000_000,
                               proc_wall_ns=220_000_000, proc_cpu_ns=2_200_000_000,
                               page_ins=2, rss_bytes=(430 if i == 0 else 400) * 2**20),
            )
            for i in range(3)
        ]
        result = perf_gate.compare_import_pairs(pairs, mode="alternating_revision")
        self.assertEqual(result["raw_verdict"], "FAIL")
        self.assertEqual(result["verdict"], "INVESTIGATE")
        entry = result["residency_buckets"]["low_page_in"]["pairs"][0]
        self.assertTrue(entry["cpu_matched"])
        self.assertTrue(entry["raw_failed"])
        self.assertNotEqual(entry["inferred_cause"], "matched_no_regression")
        self.assertEqual(entry["inferred_cause"], "inferred_extra_work_regression")

    def test_alternating_revision_clean_passes(self):
        pairs = [
            (
                _import_sample("baseline", i, wall_ns=200_000_000, decode_p50_ns=100_000_000,
                               proc_wall_ns=220_000_000, proc_cpu_ns=2_200_000_000, page_ins=2),
                _import_sample("candidate", i, wall_ns=198_000_000, decode_p50_ns=99_000_000,
                               proc_wall_ns=218_000_000, proc_cpu_ns=2_180_000_000, page_ins=3),
            )
            for i in range(3)
        ]
        result = perf_gate.compare_import_pairs(pairs, mode="alternating_revision")
        self.assertEqual(result["raw_verdict"], "PASS")
        self.assertEqual(result["cpu_matched_verdict"], "PASS")
        self.assertEqual(result["verdict"], "PASS")

    def test_residency_bucketing_separates_low_high_and_unknown(self):
        pairs = [
            # low + low -> low_page_in
            (_import_sample("baseline", 0, page_ins=5), _import_sample("candidate", 0, page_ins=64)),
            # low + high -> high_page_in
            (_import_sample("baseline", 1, page_ins=5),
             _import_sample("candidate", 1, page_ins=65, wall_ns=320_000_000, decode_p50_ns=140_000_000)),
            # missing rusage -> unknown_residency (never silently treated as low_page_in!)
            (_import_sample("baseline", 2, include_rusage=False),
             _import_sample("candidate", 2, include_rusage=False)),
        ]
        result = perf_gate.compare_import_pairs(pairs, mode="alternating_revision")
        self.assertEqual(result["residency_buckets"]["low_page_in"]["pair_count"], 1)
        self.assertEqual(result["residency_buckets"]["high_page_in"]["pair_count"], 1)
        self.assertEqual(result["residency_buckets"]["unknown_residency"]["pair_count"], 1)
        self.assertIn("process_window.page_ins", result["missing_counters"])
        self.assertIn("process_window.cpu_time_ns", result["missing_counters"])
        # Unknown residency still falls back to import_phase effective_cores explicitly.
        unk_pair = result["residency_buckets"]["unknown_residency"]["pairs"][0]
        self.assertEqual(unk_pair["cpu_match_source"], "import_phase")
        self.assertEqual(unk_pair["inferred_cause"], "unknown_missing_counters")
        self.assertEqual(result["cpu_matched_verdict"], "INCONCLUSIVE")

    def test_insufficient_matched_pairs_is_inconclusive(self):
        pairs = [
            (_import_sample("baseline", 0, page_ins=1), _import_sample("candidate", 0, page_ins=1)),
            (_import_sample("baseline", 1, page_ins=1), _import_sample("candidate", 1, page_ins=1)),
        ]
        result = perf_gate.compare_import_pairs(pairs, mode="same_binary_control", min_matched_pairs=3)
        self.assertEqual(result["verdict"], "INCONCLUSIVE")
        self.assertEqual(result["cpu_matched_verdict"], "INCONCLUSIVE")
        self.assertEqual(result["verdict_reason"], "insufficient_matched_low_page_in_pairs")

        empty = perf_gate.compare_import_pairs([], mode="same_binary_control", min_matched_pairs=1)
        self.assertEqual(empty["raw_verdict"], "INCONCLUSIVE")
        self.assertEqual(empty["verdict"], "INCONCLUSIVE")

    def test_cpu_match_symmetry_and_boundary(self):
        a = _import_sample("baseline", 0, proc_wall_ns=100_000_000, proc_cpu_ns=1_000_000_000, page_ins=1)
        # 5% exact difference relative to max (9.5 / 10.0 = 0.95 -> 5.0% diff) -> matched.
        b = _import_sample("candidate", 0, proc_wall_ns=100_000_000, proc_cpu_ns=950_000_000, page_ins=1)
        r_ab = perf_gate.compare_import_pairs([(a, b)], mode="same_binary_control", min_matched_pairs=1)
        r_ba = perf_gate.compare_import_pairs([(b, a)], mode="same_binary_control", min_matched_pairs=1)
        self.assertTrue(r_ab["residency_buckets"]["low_page_in"]["pairs"][0]["cpu_matched"])
        self.assertTrue(r_ba["residency_buckets"]["low_page_in"]["pairs"][0]["cpu_matched"])
        # Slightly beyond 5% -> excluded.
        c = _import_sample("candidate", 0, proc_wall_ns=100_000_000, proc_cpu_ns=940_000_000, page_ins=1)
        r_ac = perf_gate.compare_import_pairs([(a, c)], mode="same_binary_control", min_matched_pairs=1)
        self.assertFalse(r_ac["residency_buckets"]["low_page_in"]["pairs"][0]["cpu_matched"])
        self.assertEqual(r_ac["verdict"], "INCONCLUSIVE")

    def test_mismatched_worker_settings_rejected(self):
        b = _import_sample("baseline", 0, active_lanes=4, max_child_threads=4)
        c = _import_sample("candidate", 0, active_lanes=2, max_child_threads=4)
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.compare_import_pairs([(b, c)], mode="alternating_revision")

    def run_alternating(self, candidates):
        calls = []
        reports = iter(candidates)

        def fake_run(binary, corpus, demo_size, inputs):
            calls.append(Path(binary).name)
            r = next(reports) if len(calls) > 2 and binary == cand_bin else _base_profile("import")
            return r, {"displayTimeUnit": "ms", "traceEvents": []}, 250_000_000, {
                "user_cpu_ns": 2_000_000_000, "sys_cpu_ns": 500_000_000,
                "cpu_time_ns": 2_500_000_000, "page_ins": 1, "minor_faults": 10,
            }

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            corpus = root / "corpus"
            corpus.mkdir()
            demo = corpus / "match.dem"
            demo.write_bytes(b"demo")
            base_bin = root / "base_bin"
            cand_bin = root / "cand_bin"
            base_bin.write_bytes(b"b")
            cand_bin.write_bytes(b"c")
            out = root / "out"
            out.mkdir()
            opts = mock.Mock(
                binary=base_bin, corpus=corpus, demo=demo, output=out,
                pairs=len(candidates), workload_id="import_resident",
                cpu_match_tol=0.05, gap_threshold=0.25, cpu_time_threshold=0.10,
                page_in_threshold=64, min_matched_pairs=3,
                target_profile="baseline", require_targets=False,
            )
            buf = io.StringIO()
            with mock.patch.object(perf_gate, "_run_import_once", side_effect=fake_run), \
                 mock.patch.object(perf_gate, "corpus_files", return_value={demo: 4}), \
                 contextlib.redirect_stdout(buf):
                perf_gate.run_import_comparison(opts, "alternating_revision", cand_bin)
            saved = json.loads((out / "comparison.json").read_text())
            perf_gate.validate_comparison_report(saved)
            self.assertEqual(saved["verdict"], "PASS")
            self.assertEqual(saved["raw_summary"]["pair_count"], len(candidates))
            return calls, saved["target_check"]["passed"]

    def test_alternating_order_and_warmup_excluded(self):
        calls, passed = self.run_alternating([_base_profile() for _ in range(3)])
        self.assertTrue(passed)
        # 2 warmup runs + 3 alternating pairs (even: base,cand; odd: cand,base; even: base,cand)
        self.assertEqual(calls, [
            "base_bin", "cand_bin",
            "base_bin", "cand_bin",
            "cand_bin", "base_bin",
            "base_bin", "cand_bin",
        ])

    def test_even_import_pairs_use_exact_target_medians(self):
        reports = [_base_profile() for _ in range(4)]
        for report, rate in zip(reports, (8.0, 8.0, 9.0, 9.0)):
            report["import_summary"]["wall_throughput_gb_s"] = rate
        # 8.5 passes exactly. Rounding down or including an extra slow arm would fail.
        self.assertTrue(self.run_alternating(reports)[1])
        reports[2]["import_summary"]["wall_throughput_gb_s"] = 8.9
        self.assertFalse(self.run_alternating(reports)[1])

    def test_even_import_pairs_reject_invalid_raw_profiles(self):
        for field, value in (("cpu_cores", 18.0), ("private_path", "/private/example")):
            with self.subTest(field=field), self.assertRaises(perf_gate.GateFailure):
                reports = [_base_profile() for _ in range(4)]
                reports[-1][field] = value
                self.run_alternating(reports)

    def test_rusage_delta_rejects_negative_delta(self):
        self.assertIsNone(perf_gate._rusage_delta((100, 10, 5, 5), (90, 10, 5, 5)))
        self.assertIsNone(perf_gate._rusage_delta(None, (100, 10, 5, 5)))
        self.assertEqual(
            perf_gate._rusage_delta((100, 10, 2, 20), (150, 30, 5, 25)),
            {"user_cpu_ns": 50, "sys_cpu_ns": 20, "cpu_time_ns": 70, "page_ins": 3, "minor_faults": 5},
        )


class CameraCutGuardTests(unittest.TestCase):
    def test_soak_world_rejects_zero_camera_subject_changes(self):
        report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=True, camera_subject_changes=0)
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=True)

    def test_soak_world_accepts_one_or_more_camera_subject_changes(self):
        report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=True, camera_subject_changes=1)
        perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=True)

        report2, trace2, _ = _replay_fixture(mode="benchmark", camera="follow", soak=True, camera_subject_changes=3)
        perf_gate.validate_run(report2, trace2, "benchmark", "follow", 1, demo_size, Path("."), soak=True)

    def test_non_soak_transition_flag_enforces_lower_bound(self):
        report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=False, camera_subject_changes=0)
        # Default non-soak gate allows 0 cuts (120-tick gate finishes before death transition).
        perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=False)
        # Explicit transition check rejects 0 cuts.
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_run(
                report, trace, "pace", "eyes", 1, demo_size, Path("."),
                soak=False, require_camera_cut=True,
            )

    def test_upper_bound_still_rejected(self):
        report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=True, camera_subject_changes=602)
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=True)

    def test_radar_allows_zero_cuts_even_on_soak(self):
        report, trace, demo_size = _replay_fixture(mode="pace", camera="radar", soak=True, camera_subject_changes=0)
        perf_gate.validate_run(report, trace, "pace", "radar", 1, demo_size, Path("."), soak=True)


class TargetProfileTests(unittest.TestCase):
    def test_baseline_vs_target_11gbs_profiles(self):
        # DE #18 current baseline: ~9.86 GB/s, 1.538x wrapper tax, 476.4 MiB child RSS.
        current = _base_profile("import")
        base_check = perf_gate.evaluate_import_targets([current], "baseline")
        target_check = perf_gate.evaluate_import_targets([current], "target-11gbs")
        self.assertTrue(base_check["passed"])
        self.assertFalse(target_check["passed"])

        # Candidate meeting DE #18 goal: >=11.0 GB/s, <1.4x tax, <500 MiB RSS.
        fast = _base_profile("import")
        fast["import_summary"]["wall_ns"] = 200_000_000
        fast["import_summary"]["wall_throughput_gb_s"] = 11.36
        fast["import_summary"]["import_wrapper_tax"] = 1.35
        self.assertTrue(perf_gate.evaluate_import_targets([fast], "baseline")["passed"])
        self.assertTrue(perf_gate.evaluate_import_targets([fast], "target-11gbs")["passed"])

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            self.assertTrue(perf_gate.describe(current, [current]))
            self.assertFalse(perf_gate.describe(current, [current], target_profile="target-11gbs"))
        self.assertIn("[target target-11gbs]", buf.getvalue())

    def test_unknown_target_profile_rejected(self):
        current = _base_profile("import")
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.evaluate_import_targets([current], "nonexistent")


class PiiAndPathScrubbingTests(unittest.TestCase):
    def _clean_report(self):
        pairs = [
            (_import_sample("baseline", i), _import_sample("candidate", i))
            for i in range(3)
        ]
        return perf_gate.compare_import_pairs(pairs, mode="alternating_revision")

    def test_clean_report_passes_scrubber_and_closed_schema(self):
        report = self._clean_report()
        perf_gate.validate_comparison_report(report)

    def test_rejects_paths_and_extensions(self):
        bad_values = [
            "/Users/alice/demos/match.dem",
            "/private/var/tmp/run",
            "~/Library/Deadeye/cache",
            r"C:\Users\bob\demo.dem",
            "../other/file",
            "match_01.dem",
            "deadeye.sqlite3",
            "cached.bhc",
        ]
        for bad in bad_values:
            with self.subTest(bad=bad):
                with self.assertRaises(perf_gate.GateFailure):
                    perf_gate.assert_no_pii_or_paths({"note": bad})

    def test_rejects_steam64_int_and_string(self):
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.assert_no_pii_or_paths({"id": 76561198000000001})
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.assert_no_pii_or_paths({"note": "seen 76561198000000001 in run"})

    def test_rejects_private_keys_and_forbidden_tokens(self):
        for key in ("player_id", "steam_id", "demo_name", "filepath", "hostname", "username", "path"):
            with self.subTest(key=key):
                with self.assertRaises(perf_gate.GateFailure):
                    perf_gate.assert_no_pii_or_paths({key: "anon"})
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.assert_no_pii_or_paths({"label": "my_secret_corpus"}, forbidden_tokens=("secret_corpus",))

    def test_closed_schema_rejects_extra_field(self):
        report = self._clean_report()
        report["extra_debug"] = "harmless"
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_comparison_report(report)


class TraceCounterReconciliationTests(unittest.TestCase):
    def _first_frame(self, trace):
        return next(e for e in trace["traceEvents"] if e.get("name") == "frame")

    def test_live_hitches_follow_the_scheduled_period(self):
        # Radar work is 800 us. A 16.667 ms interval is ordinary on a 60 Hz
        # target but would require hitch snapshots on a 120 Hz target.
        report, trace, size = _replay_fixture(camera="radar", soak=False, camera_subject_changes=0,
                                             frame_gap_ns=15_866_667)
        self.assertEqual(report["frame_summary"]["frame_interval_ns"]["p95_ns"], 16_666_667)
        perf_gate.validate_run(report, trace, "pace", "radar", 1, size, Path("."))
        report["replay"]["target_period_ns"] = 8_333_333
        with self.assertRaisesRegex(perf_gate.GateFailure, "hitch count"):
            perf_gate.validate_run(report, trace, "pace", "radar", 1, size, Path("."))

    def test_rejects_missing_or_invalid_live_period(self):
        report, _, _ = _replay_fixture(soak=False)
        del report["replay"]["target_period_ns"]
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_profile(report)
        for period in (0, 3_999_999, 20_000_001, 16_666_666.0):
            report["replay"]["target_period_ns"] = period
            with self.assertRaises(perf_gate.GateFailure):
                perf_gate.validate_profile(report)
        bench, _, _ = _replay_fixture(mode="benchmark", soak=False)
        bench["replay"]["target_period_ns"] = 16_666_666
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_profile(bench)
        del bench["replay"]["target_period_ns"]
        perf_gate.validate_profile(bench)

    def test_rejects_all_six_cpu_p50_p95_1ns_counterexamples(self):
        for mode in ("pace", "benchmark"):
            for camera in ("radar", "follow", "eyes"):
                with self.subTest(mode=mode, camera=camera):
                    changes = 0 if camera == "radar" else 1
                    report, trace, demo_size = _replay_fixture(
                        mode=mode, camera=camera, soak=False, camera_subject_changes=changes
                    )
                    # Unmodified baseline passes.
                    perf_gate.validate_run(report, trace, mode, camera, 1, demo_size, Path("."), soak=False)
                    # Mutate UI CPU p50 and p95 to 1 ns in profile alone -> must reject!
                    report["frame_summary"]["work_ns"]["p50_ns"] = 1
                    report["frame_summary"]["work_ns"]["p95_ns"] = 1
                    with self.assertRaises(perf_gate.GateFailure):
                        perf_gate.validate_run(report, trace, mode, camera, 1, demo_size, Path("."), soak=False)

    def test_rejects_profile_only_counter_mutations(self):
        cases = [
            lambda f: f["fog_of_war_ns"].__setitem__("p50_ns", 1),
            lambda f: f["smoke_sim_ns"].__setitem__("p95_ns", 1),
            lambda f: f.__setitem__("peak_vram_mib", f["peak_vram_mib"] + 1),
            lambda f: f.__setitem__("hiz_tested", f["hiz_tested"] + 10),
            lambda f: f.__setitem__("hiz_culled", f["hiz_culled"] + 1),
            lambda f: f.__setitem__("dropped_frames", 1),
        ]
        for idx, mutate in enumerate(cases):
            with self.subTest(case=idx):
                report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=False)
                mutate(report["frame_summary"])
                with self.assertRaises(perf_gate.GateFailure):
                    perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=False)

    def test_rejects_trace_only_counter_mutations(self):
        cases = [
            lambda a: a.__setitem__("thread_cpu_ns", a["thread_cpu_ns"] + 1),
            lambda a: a.__setitem__("thread_cpu_ns", 0),
            lambda a: a.pop("thread_cpu_ns"),
            lambda a: a.__setitem__("fog_of_war_ns", a["fog_of_war_ns"] + 1),
            lambda a: a.__setitem__("smoke_sim_ns", a["smoke_sim_ns"] + 1),
            lambda a: a.pop("fog_of_war_ns"),
            lambda a: a.pop("smoke_sim_ns"),
            lambda a: a.__setitem__("vram_mib", a["vram_mib"] + 1),
            lambda a: a.__setitem__("hiz_tested", a["hiz_tested"] + 1),
            lambda a: a.__setitem__("hiz_culled", a["hiz_culled"] + 1),
            lambda a: a.__setitem__("dropped_frames", 1),
            lambda a: a.pop("dropped_frames"),
        ]
        for idx, mutate in enumerate(cases):
            with self.subTest(case=idx):
                report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=False)
                mutate(self._first_frame(trace)["args"])
                with self.assertRaises(perf_gate.GateFailure):
                    perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=False)

    def test_rejects_invalid_trace_arg_keys_and_values(self):
        bad_args = [
            ("unknown_key", 1),
            ("player_id", 1),
            ("thread_cpu_ns", "100"),
            ("thread_cpu_ns", 1.5),
            ("thread_cpu_ns", 1.0),
            ("thread_cpu_ns", True),
            ("thread_cpu_ns", -1),
            ("thread_cpu_ns", 1 << 64),
            ("thread_cpu_ns", 76561198000000001),
            ("hiz_culled", 101),  # > hiz_tested (100)
        ]
        for key, value in bad_args:
            with self.subTest(key=key, value=value):
                _, trace, _ = _replay_fixture(mode="pace", camera="eyes", soak=False)
                self._first_frame(trace)["args"][key] = value
                with self.assertRaises(perf_gate.GateFailure):
                    perf_gate.validate_trace(trace)

    def test_rejects_duplicate_json_key_in_trace_args(self):
        raw = '{"displayTimeUnit":"ms","traceEvents":[{"name":"process_name","ph":"M","pid":1,"tid":0,"args":{"name":"bloodhound"}},{"name":"thread_name","ph":"M","pid":1,"tid":200,"args":{"name":"deadeye.frame"}},{"name":"frame","cat":"playback","ph":"X","pid":1,"tid":200,"ts":0.0,"dur":10.0,"args":{"heap_allocs":0,"heap_bytes":0,"thread_cpu_ns":1,"thread_cpu_ns":2}}]}'
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.decode(raw)

    def test_zero_vs_absent_hiz_culled_reconciles(self):
        report, trace, demo_size = _replay_fixture(mode="pace", camera="eyes", soak=False)
        for ev in trace["traceEvents"]:
            if ev.get("name") == "frame":
                ev["args"]["hiz_culled"] = 0
        report["frame_summary"]["hiz_culled"] = 0
        report["frame_summary"]["hiz_culled_pct"] = 0
        perf_gate.validate_run(report, trace, "pace", "eyes", 1, demo_size, Path("."), soak=False)


class De19ProfileFieldsTests(unittest.TestCase):
    def _with_de19(self):
        report, _, _ = _replay_fixture(mode="pace", camera="eyes", soak=False)
        report["sqlite"]["busy_failures"] = 0
        report["sqlite"]["busy_retry_scope"] = "observed_errors_only"
        report["cpu_service"] = {
            "scope": "process",
            "cpu_clock": "CLOCK_PROCESS_CPUTIME_ID",
            "wall_ns": 1000,
            "cpu_time_ns": 500,
            "effective_cores": 0.5,
            "matched_interval": True,
        }
        report["process_resources"] = {
            "scope": "process",
            "wall_ns": 1000,
            "cpu_time_ns": 500,
            "user_cpu_ns": 300,
            "sys_cpu_ns": 200,
            "minor_faults": 10,
            "major_faults": 0,
            "inblock_ops": 0,
            "oublock_ops": 0,
            "voluntary_ctx_switches": 1,
            "involuntary_ctx_switches": 2,
            "max_rss_bytes": 1024,
            "valid_mask": 511,
        }
        report["counter_scopes"] = [
            {"counter": "process_cpu_time_ns", "unit": "ns", "scope": "process", "available": True},
        ]
        report["missing_counters"] = ["sqlite_internal_busy_retries"]
        report["caveat"] = perf_gate.CONTENTION_CAVEAT
        return report

    def test_accepts_live_de19_profile_fields(self):
        perf_gate.validate_profile(self._with_de19())

    def test_rejects_bad_caveat_and_extra_field(self):
        bad = self._with_de19()
        bad["caveat"] = "wrong caveat"
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_profile(bad)
        extra = self._with_de19()
        extra["unexpected_field"] = 1
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.validate_profile(extra)


class ImportWorkerBudgetTests(unittest.TestCase):
    def _import_fixture(self, task_threads, active_lanes, max_child_threads):
        report = _base_profile("import")
        report["task_threads"] = task_threads
        a = report["import_summary"]
        a["demo_count"] = active_lanes
        a["active_lanes"] = active_lanes
        a["max_child_threads"] = max_child_threads
        a["max_worker_count"] = max_child_threads
        a["total_child_cpu_ns"] = active_lanes * 100_000_000
        a["child_cpu_ns"] = _lat(100_000_000, count=active_lanes)
        a["worker_segment_count"] = active_lanes
        a["total_segment_heap_allocs"] = active_lanes * 10
        a["total_segment_heap_bytes"] = active_lanes * 1000
        a["total_input_bytes"] = active_lanes * 1_000_000
        a["total_bhc_bytes"] = active_lanes * 100_000
        a["wall_ns"] = 200_000_000
        a["startup_ns"] = 1_000_000
        a["library_open_ns"] = 500_000
        a["entry_to_ready_ns"] = 201_000_000
        a["wall_throughput_gb_s"] = a["total_input_bytes"] / a["wall_ns"]
        a["bhc_amplification"] = a["total_bhc_bytes"] / a["total_input_bytes"]
        a["bh_parse_ns"] = _lat(50_000_000, count=active_lanes)
        a["bh_prep_ns"] = _lat(10_000_000, count=active_lanes)
        a["bh_keyframe_scan_ns"] = _lat(9_000_000, count=active_lanes)
        a["bh_merge_ns"] = _lat(2_000_000, count=active_lanes)
        a["bh_stats_ns"] = _lat(1_000_000, count=active_lanes)
        a["mmap_ns"] = _lat(1_000_000, count=active_lanes)
        a["fingerprint_ns"] = _lat(20_000_000, count=active_lanes)
        a["unmap_ns"] = _lat(1_000_000, count=active_lanes)
        a["match_summary_ns"] = _lat(2_000_000, count=active_lanes)
        a["bhc_encode_ns"] = _lat(4_000_000, count=active_lanes)
        a["bhc_write_ns"] = _lat(5_000_000, count=active_lanes)
        a["stage_write_ns"] = _lat(1_000_000, count=active_lanes)
        a["sqlite_commit_ns"] = _lat(1_000_000, count=active_lanes)
        a["total_import_ns"] = _lat(81_000_000, count=active_lanes)
        a["per_demo_import_gb_s"] = a["total_input_bytes"] / (active_lanes * 81_000_000)
        a["bh_parse_gb_s"] = a["total_input_bytes"] / (active_lanes * (10 + 50 + 2 + 1) * 1_000_000)
        a["import_wrapper_tax"] = (active_lanes * 81_000_000) / (active_lanes * 50_000_000)
        report["sqlite"] = {
            "wal_bytes": 4096,
            "catalog_load_ns": 500_000,
            "commit_count": 1,
            "commit_p50_ns": 1_000_000,
            "commit_p95_ns": 1_000_000,
            "commit_max_ns": 1_000_000,
            "busy_retries": 0,
        }
        events = []

        def meta(tid):
            events.append({
                "name": "thread_name" if tid else "process_name",
                "ph": "M", "pid": 1, "tid": tid,
                "args": {"name": perf_gate.lane_label(tid)},
            })

        def span(name, cat, tid, start_ns, dur_ns, args=None):
            ev = {
                "name": name, "cat": cat, "ph": "X", "pid": 1, "tid": tid,
                "ts": start_ns / 1000.0, "dur": dur_ns / 1000.0,
            }
            if args is not None:
                ev["args"] = args
            events.append(ev)

        meta(0)
        meta(2)
        span("library_open", "storage", 2, 100_000, 500_000)
        for lane in range(active_lanes):
            host = (1 + 2 * lane) if lane < 4 else (40 + lane)
            for tid in (host, 10 + lane, 20 + lane, 30 + lane):
                meta(tid)
            for w in range(max_child_threads):
                meta(1000 + 1024 * lane + w)
        span("catalog_update", "storage", 2, 90_000_000, 2_000_000)
        span("sqlite_commit", "storage", 2, 90_000_000, 1_500_000)
        span("catalog_load", "storage", 2, 90_500_000, 500_000)
        for lane in range(active_lanes):
            host = (1 + 2 * lane) if lane < 4 else (40 + lane)
            span("worker_request", "host", host, 2_000_000, 79_000_000)
            span("mmap", "host", host, 3_000_000, 1_000_000)
            span("fingerprint", "host", 10 + lane, 4_000_000, 20_000_000)
            span("bh_prep", "bloodhound", host, 4_000_000, 10_000_000)
            span("bh_keyframe_scan", "bloodhound", host, 4_500_000, 9_000_000)
            span("bh_parse", "bloodhound", host, 14_000_000, 50_000_000)
            for w in range(max_child_threads):
                span("bh_worker_seg", "bloodhound.worker", 1000 + 1024 * lane + w,
                     15_000_000, 10_000_000, {"heap_allocs": 10 if w == 0 else 0, "heap_bytes": 1000 if w == 0 else 0})
            span("bh_merge", "bloodhound", host, 64_000_000, 2_000_000)
            span("unmap", "host", host, 66_000_000, 1_000_000)
            span("match_summary", "host", 30 + lane, 67_000_000, 2_000_000)
            span("bh_stats", "bloodhound", 30 + lane, 67_500_000, 1_000_000)
            span("bhc_encode", "bloodhound", host, 67_000_000, 4_000_000)
            span("bhc_write", "storage", 20 + lane, 72_000_000, 5_000_000)
            span("stage_write", "storage", 20 + lane, 77_000_000, 1_000_000)
        a["worker_segment_count"] = active_lanes * max_child_threads
        return report, {"displayTimeUnit": "ms", "traceEvents": events}

    def test_accepts_ceiling_3_worker_and_6x4_overlap_budgets(self):
        self.assertEqual(perf_gate.max_import_thread_budget(10, 3), 12)
        self.assertEqual(perf_gate.max_import_thread_budget(18, 6), 24)
        self.assertEqual(perf_gate.max_import_thread_budget(18, 1), 18)
        for task_threads, lanes, child_threads in ((10, 3, 4), (18, 6, 4)):
            report, trace = self._import_fixture(task_threads, lanes, child_threads)
            with mock.patch.object(perf_gate, "validate_catalog"):
                perf_gate.validate_run(report, trace, "import", "", 1, 1_000_000, Path("."), False, {})

    def test_rejects_excessive_worker_thread_budgets(self):
        for task_threads, lanes, child_threads in ((10, 3, 5), (18, 6, 5), (18, 1, 19)):
            report, trace = self._import_fixture(task_threads, lanes, child_threads)
            with mock.patch.object(perf_gate, "validate_catalog"):
                with self.assertRaises(perf_gate.GateFailure):
                    perf_gate.validate_run(report, trace, "import", "", 1, 1_000_000, Path("."), False, {})


class PairedReplayTests(unittest.TestCase):
    def run_pairs(self, slow=(), fault=None, pairs=4, mode="pace", legacy_candidate=None):
        report, trace, demo_size = _replay_fixture(mode=mode, camera="follow", soak=False)
        period = report["replay"]["target_period_ns"]
        old, new = 500_000_000, 550_000_000
        calls = []
        reference = str(Path(sys.executable).resolve())

        def run(command, **kwargs):
            index = len(calls) // 2
            candidate = command[0] != reference
            calls.append(candidate)
            if candidate == legacy_candidate:
                report["replay"].pop("target_period_ns", None)
            else:
                report["replay"]["target_period_ns"] = period
            report["peak_rss_bytes"] = new if candidate and index in slow else old
            status, stderr = 0, b""
            if "--compare-baseline" in command:
                previous = json.loads(Path(command[-1]).read_bytes())
                stderr = b"Baseline check passed (within +10% p95 latency, +5% RSS, 0 sequential fallbacks)."
                if report["peak_rss_bytes"] > previous["peak_rss_bytes"]:
                    stderr = b"  - peak_rss_bytes regressed from 500000000 to 550000000 (limit +5% RSS)"
                    status = 8
                if fault == "missing":
                    stderr = b""
                if fault == "disagree":
                    status = 0
                    stderr = b"Baseline check passed (within +10% p95 latency, +5% RSS, 0 sequential fallbacks)."
                if fault == "mismatch":
                    report["replay"]["width_px"] += 1
                if fault == "period":
                    report["replay"]["target_period_ns"] += 1
                if fault == "threads":
                    report["task_threads"] += 1
                if fault == "drop":
                    report["frame_summary"]["dropped_frames"] = 1
            Path(command[command.index("--trace") + 1]).write_text(json.dumps(trace))
            return perf_gate.subprocess.CompletedProcess(command, status, json.dumps(report).encode(), stderr)

        with tempfile.TemporaryDirectory() as d:
            demo = Path(d) / "private.dem"
            demo.write_bytes(bytes(demo_size))
            view = "follow-live" if mode == "pace" else "follow-1x"
            argv = ["gate", "candidate", "--pair-replay", reference, "--view", view,
                    "--pairs", str(pairs), d, str(demo)]
            with mock.patch.object(sys, "argv", argv), mock.patch.object(perf_gate, "seed_replay"), \
                    mock.patch.object(perf_gate.subprocess, "run", side_effect=run):
                perf_gate.main()
        return calls

    def test_balanced_order_omits_warmup_and_scores_candidate_first(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            calls = self.run_pairs(slow=(0, 2, 4))
        self.assertEqual(calls, [False, True] + [False, True, True, False] * 2)
        self.assertIn("2/4", output.getvalue())
        self.assertNotIn("private.dem", output.getvalue())
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(perf_gate.GateFailure, "regression"):
            self.run_pairs(slow=(1, 2, 4))

    def test_legacy_period_only_matches_offscreen_zero(self):
        for legacy in (False, True):
            with self.subTest(legacy_candidate=legacy), contextlib.redirect_stdout(io.StringIO()):
                self.run_pairs(mode="benchmark", legacy_candidate=legacy)
                with self.assertRaisesRegex(perf_gate.GateFailure, "pacing period"):
                    self.run_pairs(legacy_candidate=legacy)
                with self.assertRaisesRegex(perf_gate.GateFailure, "paired replay workload changed"):
                    self.run_pairs(mode="benchmark", legacy_candidate=legacy, fault="threads")
        with self.assertRaisesRegex(perf_gate.GateFailure, "paired replay workload changed"):
            self.run_pairs(fault="period")

    def test_bad_pairs_fail_immediately(self):
        for fault in ("missing", "disagree", "mismatch", "drop"):
            with self.subTest(fault=fault), self.assertRaises(perf_gate.GateFailure):
                self.run_pairs(slow=(1,), fault=fault)
        for count in (2, 5):
            with self.assertRaisesRegex(perf_gate.GateFailure, "even"):
                self.run_pairs(pairs=count)

    def test_benchmark_limits_and_missing_timing(self):
        report, _, _ = _replay_fixture(mode="benchmark", soak=False)
        before = perf_gate.replay_metrics(report)
        key = "frame.seek_submit_ns"
        after = before.copy()
        after[key] += before[key] // 10
        self.assertFalse(perf_gate.replay_regressions(before, after))
        after[key] += 1
        after["frame.playback_allocs"] += 1
        self.assertEqual(perf_gate.replay_regressions(before, after), {key, "frame.playback_allocs"})
        report["frame_summary"]["seek_submit_ns"]["p95_ns"] = 0
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.replay_metrics(report)


class LibraryGateTests(unittest.TestCase):
    @staticmethod
    def profile():
        return {"workload": dict(version=1, matches=2_000, bookmarks=2_000, demo_bytes=1_000_000,
                                 cpu_model="unknown", cpu_cores=8, task_threads=8),
                "samples": [dict(library_open_ns=20_000_000, catalog_update_ns=4_000_000)
                            for _ in range(perf_gate.LIBRARY_TRIALS)]}

    def test_scaled_library_rejects_sustained_open_or_write_slowdown(self):
        for key in ("library_open_ns", "catalog_update_ns"):
            with self.subTest(metric=key), contextlib.redirect_stdout(io.StringIO()):
                current = self.profile()
                current["samples"][0][key] *= 2
                self.assertTrue(perf_gate.compare_library(current, self.profile()))
                for row in current["samples"][1:]:
                    row[key] *= 2
                self.assertFalse(perf_gate.compare_library(current, self.profile()))

    def test_rejects_incompatible_or_incomplete_baseline(self):
        for field in ("matches", "bookmarks", "demo_bytes", "task_threads", "version"):
            with self.subTest(field=field), self.assertRaises(perf_gate.GateFailure):
                prior = self.profile()
                prior["workload"][field] += 1
                perf_gate.compare_library(self.profile(), prior)
        for change in (lambda r: r.pop(), lambda r: r[0].pop("library_open_ns"),
                       lambda r: r[1].update(catalog_update_ns=0), lambda r: r[1].update(path="private")):
            prior = self.profile()
            change(prior["samples"])
            with self.assertRaises(perf_gate.GateFailure):
                perf_gate.compare_library(self.profile(), prior)

    def test_cached_relink_needs_real_storage_trace(self):
        profile, trace = ImportWorkerBudgetTests()._import_fixture(8, 1, 1)
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.library_sample(profile, trace, 1_000_000)
        profile["import_summary"]["cached_count"] = 1
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.library_sample(profile, trace, 1_000_000)
        profile["import_summary"]["cache_restore_ns"] = _lat(1_000_000)
        trace["traceEvents"] = [e for e in trace["traceEvents"] if e["name"] not in ("bh_parse", "bhc_write")]
        trace["traceEvents"].append(dict(name="cache_restore", cat="storage", ph="X", pid=1,
                                         tid=1, ts=30_000, dur=1_000))
        sample = perf_gate.library_sample(profile, trace, 1_000_000)
        self.assertEqual(sample, dict(library_open_ns=500_000, catalog_update_ns=2_000_000))
        trace["traceEvents"] = [e for e in trace["traceEvents"] if e["name"] != "catalog_update"]
        with self.assertRaises(perf_gate.GateFailure):
            perf_gate.library_sample(profile, trace, 1_000_000)

    def test_relink_requires_preserved_bookmarks_and_position(self):
        with contextlib.closing(sqlite3.connect(":memory:")) as db:
            db.executescript("""
                CREATE TABLE matches(digest PRIMARY KEY,path,bytes,mtime,map,team_a,team_b,
                                     score_a,score_b,rounds,players,favorite,tick,player,reviewed);
                CREATE TABLE notes(digest,tick,player,round_no,body);
                INSERT INTO matches(digest,path) VALUES('real','original.dem');
            """)
            target = perf_gate.seed_library(db, 4)
            perf_gate.verify_library(db, 4, target)
            for sql in ("UPDATE matches SET path='old.dem'", "UPDATE matches SET tick=0",
                        "UPDATE notes SET body='changed'", "DELETE FROM notes WHERE digest='real'"):
                with self.subTest(sql=sql):
                    db.execute("SAVEPOINT change")
                    db.execute(sql)
                    with self.assertRaises(perf_gate.GateFailure):
                        perf_gate.verify_library(db, 4, target)
                    db.execute("ROLLBACK TO change")
                    db.execute("RELEASE change")


if __name__ == "__main__":
    unittest.main()
