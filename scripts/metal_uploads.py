#!/usr/bin/env python3
"""Validate one cold-start DEADEYE_METAL_UPLOADS log and report anonymous totals.

Host and source times are elapsed durations. They can overlap GPU work and
nested stages. Device allocations and physical footprint also overlap.
"""
import argparse
import json
import sys

from metal_passes import unique_object, unsigned

UPLOAD = b"DEADEYE_METAL_UPLOADS"
STAGE = b"DEADEYE_MAP_STAGE"
WRAPS = ("geometry_wrap", "region_wrap", "slice_wrap")
FLAGS = ("read_failed", "upload_failed", "archive_hit")
MEMORY = ("device_start_bytes device_end_bytes footprint_start_bytes footprint_end_bytes "
          "heap_count heap_size_bytes heap_used_bytes heap_allocated_bytes texture_bytes").split()
HOST = "geometry_ns texture_ns commit_ns wait_ns reuse_wait_ns".split()
SOURCE = ("read_block_bytes read_staging_peak_bytes read_bytes read_payload_bytes read_calls read_ns "
          "copied_bytes copy_ns single_bytes region_bytes geometry_bytes").split()
COUNTERS = set(MEMORY + HOST + SOURCE + (
    "wall_ns read_failures max_buffer_bytes copied_calls single_calls region_calls texture_count "
    "texture_2d_count texture_failures standalone_2d_count pipeline_count first_commit_ns gpu_sum_ns failed pending"
).split())
REQUIRED = set(("pack_open create load_solid prepare_map geometry_textures upload_tables final_wait "
                "decode_shared decode_vm decode_players decode_effects upload_shared total_lru_miss").split())
FIRST = "first_setup first_world_submit first_ui_prepare first_world_finish first_ui_layout first_present first_readback".split()
VM_INDEX = {"vm_index_hit", "vm_index_miss"}
STAGES = REQUIRED | set(FIRST) | VM_INDEX | set(("sidecar_hit sidecar_miss sidecar_build sidecar_save "
                                               "upload_players upload_vm upload_effects").split())


def require(condition):
    if not condition:
        raise ValueError


def numbers(record, names):
    require(isinstance(record, dict) and record.keys() == set(names) and all(unsigned(v) for v in record.values()))


def scope(record, name):
    r = record
    require(isinstance(r, dict) and r.keys() == COUNTERS | {*WRAPS, *FLAGS, "commands", "scope"})
    require(r["scope"] == name and all(type(r[k]) is bool for k in FLAGS) and all(unsigned(r[k]) for k in COUNTERS))
    require(not any(r[k] for k in ("read_failed", "upload_failed", "failed", "pending", "read_failures", "texture_failures")))
    wall = r["wall_ns"]
    require(wall and all(r[k] <= wall for k in (*HOST, "read_ns", "copy_ns", "first_commit_ns")))
    require(r["texture_2d_count"] <= r["texture_count"] and r["heap_used_bytes"] <= r["heap_size_bytes"])
    for key in WRAPS:
        w = r[key]
        numbers(w, ("attempts", "failures", "requested_bytes", "wrapped_bytes", "wall_ns"))
        require(w["wall_ns"] <= wall and w["failures"] <= w["attempts"])
        require(bool(w["attempts"]) == bool(w["requested_bytes"]) and
                bool(w["attempts"] - w["failures"]) == bool(w["wrapped_bytes"]))
    for kind in ("read", "copied", "single", "region"):
        require(bool(r[kind + "_calls"]) == bool(r[kind + "_bytes"]))
    block, peak = r["read_block_bytes"], r["read_staging_peak_bytes"]
    require(r["read_bytes"] == r["read_payload_bytes"] and bool(peak) == bool(r["read_bytes"]))
    require((not block or name == "map") and peak in (0, block, block * 2))
    require(r["single_calls"] == sum(r[k]["attempts"] - r[k]["failures"] for k in ("geometry_wrap", "slice_wrap")))
    require(r["region_bytes"] == 0 or r["region_wrap"]["wrapped_bytes"] > 0)

    commands = r["commands"]
    require(isinstance(commands, list) and commands)
    payload = gpu = previous = 0
    for c in commands:
        numbers(c, ("commit_ns", "status", "payload_bytes", "gpu_start_ns", "gpu_end_ns"))
        require(c["status"] == 4 and c["payload_bytes"])
        require(previous <= c["commit_ns"] <= c["gpu_start_ns"] < c["gpu_end_ns"] <= wall)
        previous = c["commit_ns"]
        payload += c["payload_bytes"]
        # Metal command intervals may overlap. Sum their durations as the producer does.
        gpu += c["gpu_end_ns"] - c["gpu_start_ns"]
    first = commands[0]
    require(first["commit_ns"] == r["first_commit_ns"] and gpu == r["gpu_sum_ns"])
    require(r["geometry_bytes"] <= payload == sum(r[k] for k in ("read_bytes", "copied_bytes", "single_bytes", "region_bytes")))
    return {
        "wall_ns": wall, "payload_bytes": payload,
        "source": {**{k: r[k] for k in SOURCE}, "wrap_ns": sum(r[k]["wall_ns"] for k in WRAPS),
                   "wrapped_bytes": sum(r[k]["wrapped_bytes"] for k in WRAPS)},
        "host": {k: r[k] for k in HOST},
        "gpu": {"commands": len(commands), "gpu_sum_ns": gpu, "first_commit_ns": first["commit_ns"],
                "first_commit_to_gpu_ns": first["gpu_start_ns"] - first["commit_ns"]},
        "memory": {k: r[k] for k in MEMORY},
    }


def summarize(lines):
    result, stages = {}, {}
    for raw in lines:
        line = raw.lstrip()
        if not line.startswith((UPLOAD, STAGE)):
            continue
        marker, _, data = line.partition(b" ")
        require(marker in (UPLOAD, STAGE) and line.endswith(b"\n"))
        rec = json.loads(data, object_pairs_hook=unique_object)
        if marker == UPLOAD:
            require(len(result) < 2)
            name = ("map", "other")[len(result)]
            result[name] = scope(rec, name)
        else:
            require(isinstance(rec, dict) and rec.keys() == {"stage", "start_ns", "end_ns"})
            name, start, end = rec["stage"], rec["start_ns"], rec["end_ns"]
            require(isinstance(name, str) and name in STAGES and name not in stages)
            require(unsigned(start) and unsigned(end) and 0 < start < end)
            stages[name] = (start, end)
    require(len(result) == 2)
    if stages:
        require(REQUIRED <= stages.keys() and ("sidecar_hit" in stages) != ("sidecar_miss" in stages))
        require(("sidecar_build" in stages) == ("sidecar_miss" in stages))
        # Index lookup is part of viewmodel decode. Other work can overlap
        # creation or move between decode and upload as scheduling changes.
        index = VM_INDEX & stages.keys()
        require(len(index) <= 1)
        if index:
            a, b = stages[index.pop()]
            require(stages["decode_vm"][0] <= a < b <= stages["decode_vm"][1])
        start, end = stages["total_lru_miss"]
        require(all(start <= a < b <= end for k, (a, b) in stages.items() if k not in FIRST))
        if stages.keys() & set(FIRST):
            for k in FIRST:
                require(k in stages and stages[k][0] >= end)
                end = stages[k][1]
        result["stages_ns"] = {k: b - a for k, (a, b) in sorted(stages.items())}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", help="stderr from one cold 3D launch, or - for stdin")
    args = parser.parse_args()
    try:
        if args.log == "-":
            result = summarize(sys.stdin.buffer)
        else:
            with open(args.log, "rb") as stream:
                result = summarize(stream)
    except OSError:
        parser.error("could not read Metal diagnostics")
    except (ValueError, RecursionError):
        parser.error("invalid, failed or incomplete Metal upload diagnostics")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
