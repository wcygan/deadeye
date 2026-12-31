"""Synthetic checks for Metal stage accounting. No GPU or recording needed."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import metal_passes as mp


def frame(number=1, optional=False):
    # The forward stages overlap by 200 ns. The gap before present is 100 ns.
    stages = [["forward", "vertex", 0, 400], ["forward", "fragment", 200, 500],
              ["present", "vertex", 800, 100], ["present", "fragment", 900, 100]]
    if optional:
        stages[2:2] = [["hiz", "compute", 250, 120], ["hiz", "compute", 450, 130]]
    return dict(frame=number, gpu_ns=1050, invalid=0, span_ns=1000, covered_ns=900,
                overlap_ns=450 if optional else 200, stages=stages)


def line(record):
    return mp.MARKER + b" " + json.dumps(record).encode() + b"\n"


class MetalPassTests(unittest.TestCase):
    def test_tail_excludes_startup_and_sums_repeated_stages_before_percentiles(self):
        lines = [b"unrelated output\n", line(frame(1, True)), line(frame(2)), line(frame(3, True))]
        result = mp.summarize(lines, last=2, expect=3)
        self.assertEqual((result["first_frame"], result["last_frame"]), (2, 3))
        self.assertEqual(result["stages"]["hiz.compute"], dict(active_frames=1, p50_ns=0, p95_ns=250))
        self.assertEqual(result["timings"]["covered"]["p50_ns"], 900)
        self.assertEqual(result["timings"]["overlap"]["p95_ns"], 450)
        self.assertEqual(mp.percentiles(range(1, 21)), dict(p50_ns=10, p95_ns=19))

    def test_rounding_is_allowed_but_inconsistent_intervals_fail(self):
        record = frame()
        record.update(span_ns=1001, covered_ns=901, overlap_ns=199)
        mp.summarize([line(record)], 1)
        for key in ("span_ns", "covered_ns", "overlap_ns"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                mp.summarize([line(dict(record, **{key: record[key] + 30}))], 1)
        # Preserve total duration and span while changing the overlap.
        record["stages"][1][2] += 50
        with self.assertRaises(ValueError):
            mp.summarize([line(record)], 1)

    def test_requires_complete_single_run_including_unselected_frames(self):
        for numbers, last, expect in (([], 1, None), ([1], 0, None), ([1], 2, None), ([1], 1, 2),
                                      ([2], 1, None), ([1, 1], 1, None), ([1, 3, 4], 1, None)):
            with self.subTest(numbers=numbers), self.assertRaises(ValueError):
                mp.summarize([line(frame(i)) for i in numbers], last, expect)

    def test_invalid_data_is_rejected_without_echoing_input(self):
        original = frame()
        first = line(original)
        for bad in (mp.MARKER + b" private", first.replace(b'"frame":', b'"frame":1,"frame":'),
                    line({"available": 0}), line(dict(original, invalid=1)), line(dict(original, gpu_ns=0)),
                    line(dict(original, frame=True)), line(dict(original, private="field")),
                    line(dict(original, stages=[])), line(dict(original, stages=original["stages"][:-1]))):
            with self.assertRaises(ValueError) as error:
                mp.summarize([bad, line(frame(2))], last=1)
            self.assertNotIn("private", str(error.exception))

    def test_rejects_unknown_or_malformed_stages(self):
        for stage in (["private", "compute", 0, 400], ["forward", "compute", 0, 400],
                      ["forward", "vertex", -1, 400], ["forward", "vertex", 0, 400.0],
                      ["forward", "vertex", 0, 2**64], ["forward"], None):
            record = frame()
            record["stages"][0] = stage
            with self.subTest(stage=stage), self.assertRaises(ValueError):
                mp.summarize([line(record)], 1)


if __name__ == "__main__":
    unittest.main()
