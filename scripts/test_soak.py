"""Deterministic replay soak gate checks. No process or demo required."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import soak


def samples():
    return [dict(rss_mib=400, fds=12, threads=24, p90_ms=20, cycle_ms=500) for _ in range(12)]


class SoakTests(unittest.TestCase):
    def test_one_late_spike_does_not_show_sustained_growth(self):
        rows = samples()
        rows[-1]["rss_mib"] = 1000
        report = soak.assess(rows, 12)
        self.assertEqual(report["failures"], [])
        self.assertEqual(report["metrics"]["rss_mib"]["peak"], 1000)

    def test_each_resource_and_latency_can_fail_alone(self):
        for metric, step in {"rss_mib": 20, "fds": 2, "threads": 2, "p90_ms": 8}.items():
            with self.subTest(metric=metric):
                rows = samples()
                for n, row in enumerate(rows):
                    row[metric] += n * step
                self.assertEqual(soak.assess(rows, 12)["failures"], [metric])

    def test_slow_view_transitions_fail_despite_fast_acknowledgements(self):
        rows = samples()
        for row in rows[6:]:
            row["cycle_ms"] = 1500
        self.assertEqual(soak.assess(rows, 12)["failures"], ["cycle_ms"])

    def test_latency_needs_absolute_and_relative_degradation(self):
        for first, last in ((5, 40), (100, 180)):
            rows = samples()
            for i, row in enumerate(rows):
                row["p90_ms"] = first if i < 6 else last
            self.assertEqual(soak.assess(rows, 12)["failures"], [])

    def test_incomplete_samples_and_invalid_middle_measurement_fail(self):
        for n, expected in ((0, 0), (8, 8), (11, 12), (12, 11)):
            with self.assertRaises(soak.SoakFailure):
                soak.assess(samples()[:n], expected)
        for bad in (None, -1, 0, True, "12", 2.5, float("nan"), float("inf")):
            rows = samples()
            rows[5]["fds" if bad == 2.5 else "rss_mib"] = bad
            with self.assertRaises(soak.SoakFailure):
                soak.assess(rows, 12)
        rows = samples()
        del rows[5]["p90_ms"]
        with self.assertRaises(soak.SoakFailure):
            soak.assess(rows, 12)

    def test_timeout_or_exit_cannot_pass_on_a_stale_reply(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Mock()
            app.poll.return_value = None
            replay = soak.Replay(app, Path(temp))
            (replay.dev / "ack.json").write_text('{"id": 0, "ok": true}')
            with patch("soak.time.monotonic", side_effect=[0, 1, 7]), patch("soak.time.sleep"):
                with self.assertRaisesRegex(soak.SoakFailure, "timed out"):
                    replay.command("state")
            app.poll.return_value = 0
            with self.assertRaisesRegex(soak.SoakFailure, "exited"):
                replay.command("state")


if __name__ == "__main__":
    unittest.main()
