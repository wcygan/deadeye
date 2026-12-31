#!/usr/bin/env python3
"""Summarize the last N world submissions in one DEADEYE_METAL_PASSES stderr log."""
import argparse
from collections import Counter, deque
import json
import sys

MARKER = b"DEADEYE_METAL_PASSES"
TIMES = ("gpu_ns", "span_ns", "covered_ns", "overlap_ns")
RENDER = ("cut_depth fire_overlay shadow sky prepass forward transparent smoke_half "
          "smoke_upsample smoke_full exposure_clear present").split()
STAGES = {(name, kind) for name in RENDER for kind in ("vertex", "fragment")}
STAGES.update((name, "compute") for name in ("cull_icb", "cull_indirect", "hiz", "gtao", "exposure_bloom"))
STAGES.add(("scene_copy", "blit"))


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError
    return result


def unsigned(n):
    return type(n) is int and 0 <= n < 2**64


def parse_frame(raw, expected):
    frame = json.loads(raw, object_pairs_hook=unique_object)
    if not isinstance(frame, dict) or frame.keys() != {"frame", "invalid", "stages", *TIMES}:
        raise ValueError
    if (not all(unsigned(frame[k]) for k in ("frame", "invalid", *TIMES)) or
            frame["frame"] != expected or frame["invalid"] or not frame["gpu_ns"]):
        raise ValueError
    stages = frame["stages"]
    if not isinstance(stages, list) or not 1 <= len(stages) <= 48:
        raise ValueError

    durations, counts = Counter(), Counter()
    previous = end = covered = 0
    for stage in stages:
        if not isinstance(stage, list) or len(stage) != 4:
            raise ValueError
        name, kind, start, duration = stage
        if not isinstance(name, str) or not isinstance(kind, str) or (name, kind) not in STAGES:
            raise ValueError
        if not unsigned(start) or not unsigned(duration) or start < previous or not unsigned(start + duration):
            raise ValueError
        previous = start
        covered += max(0, start + duration - max(start, end))
        end = max(end, start + duration)
        counts[name, kind] += 1
        durations[f"{name}.{kind}"] += duration

    if (stages[0][2] != 0 or not covered or
            any(counts[name, "vertex"] != counts[name, "fragment"] for name in RENDER) or
            any(counts[name, "vertex"] != 1 for name in ("forward", "present"))):
        raise ValueError
    # Each start and duration rounds independently to the nearest ns. A stage
    # can move the union by up to 1.5 ns (0.5 start + 1 end), overlap by 2 ns.
    n = len(stages)
    overlap = sum(durations.values()) - covered
    if (abs(frame["span_ns"] - end) > 1 or not 0 < frame["covered_ns"] <= frame["span_ns"] or
            abs(frame["covered_ns"] - covered) > (3 * n + 1) // 2 or
            abs(frame["overlap_ns"] - overlap) > 2 * n or
            abs(frame["covered_ns"] + frame["overlap_ns"] - sum(durations.values())) > n // 2 + 1):
        raise ValueError
    return frame, durations


def percentiles(values):
    ordered = sorted(values)
    return {f"p{p}_ns": ordered[(len(ordered) * p - 1) // 100] for p in (50, 95)}


def summarize(lines, last, expect=None):
    if not 0 < last <= sys.maxsize or (expect is not None and expect < last):
        raise ValueError("invalid sample window")
    window = deque(maxlen=last)
    count = 0
    for number, line in enumerate(lines, 1):
        line = line.lstrip()
        if not line.startswith(MARKER):
            continue
        count += 1
        try:
            if not line.startswith(MARKER + b" "):
                raise ValueError
            window.append(parse_frame(line[len(MARKER):], count))
        except (ValueError, RecursionError):
            raise ValueError(f"invalid, unavailable or out-of-sequence Metal samples on line {number}") from None
    if count < last or (expect is not None and expect != count):
        raise ValueError(f"unexpected frame count ({count})")

    keys = sorted({key for _, durations in window for key in durations})
    return {
        "frames": last, "first_frame": count - last + 1, "last_frame": count,
        "timings": {k[:-3]: percentiles(f[k] for f, _ in window) for k in TIMES},
        "stages": {k: {"active_frames": sum(k in d for _, d in window),
                       **percentiles(d[k] for _, d in window)} for k in keys},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", help="stderr from one run, or - for stdin")
    parser.add_argument("--last", type=int, required=True, help="number of final frames to summarize")
    parser.add_argument("--expect", type=int, help="require this many total frames including warmup")
    args = parser.parse_args()
    try:
        if args.log == "-":
            result = summarize(sys.stdin.buffer, args.last, args.expect)
        else:
            with open(args.log, "rb") as stream:
                result = summarize(stream, args.last, args.expect)
    except OSError:
        parser.error("could not read Metal diagnostics")
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
