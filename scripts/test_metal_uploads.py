"""Synthetic cold-start diagnostics. No map, app or GPU needed."""
from contextlib import redirect_stderr
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import metal_uploads as mu


def record(name="map"):
    r = dict.fromkeys(mu.COUNTERS, 0)
    r.update(dict.fromkeys(mu.FLAGS, False))
    for key in mu.WRAPS:
        r[key] = dict(attempts=0, failures=0, requested_bytes=0, wrapped_bytes=0, wall_ns=0)
    r.update(scope=name, wall_ns=900, first_commit_ns=100, gpu_sum_ns=400, copied_bytes=300, copied_calls=2,
             commands=[dict(commit_ns=100, gpu_start_ns=200, gpu_end_ns=400, payload_bytes=100, status=4),
                       dict(commit_ns=300, gpu_start_ns=350, gpu_end_ns=550, payload_bytes=200, status=4)])
    if name == "map":
        r.update(copied_bytes=0, copied_calls=0, geometry_bytes=100, read_bytes=300, read_payload_bytes=300,
                 read_block_bytes=16 << 20, read_staging_peak_bytes=32 << 20, read_calls=2, read_ns=70)
    return r


def line(data, marker=mu.UPLOAD):
    return marker + b" " + json.dumps(data).encode() + b"\n"


def stages(**overrides):
    spans = dict.fromkeys(mu.REQUIRED | {"sidecar_hit"}, (10000, 12000))
    spans.update(overrides)
    return [line(dict(stage=k, start_ns=a, end_ns=b), mu.STAGE) for k, (a, b) in spans.items()]


class MetalUploadTests(unittest.TestCase):
    def test_optional_index_and_overlapping_startup_work(self):
        launches = [line(record()), line(record("other"))]
        timing = dict(create=(10100, 10500), decode_shared=(10200, 11000), decode_vm=(10300, 10700),
                      decode_effects=(11400, 11500), upload_shared=(11200, 11800))
        for k in ("vm_index_hit", "vm_index_miss"):
            data = stages(**timing, **{k: (10400, 10460)})
            report = mu.summarize(launches + data)["stages_ns"]
            self.assertEqual((report[k], report["create"], report["decode_effects"]), (60, 400, 100))
        for bad in (dict(vm_index_hit=(10250, 10350)), dict(vm_index_miss=(10600, 10701)),
                    dict(vm_index_hit=(10400, 10460), vm_index_miss=(10480, 10500))):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                mu.summarize(launches + stages(**timing, **bad))

    def test_direct_and_mapped_sources_and_overlapping_commands(self):
        other = line(record("other"))
        r = record()
        report = mu.summarize([b"private\n", line(r), other, *stages()])
        self.assertEqual(report["map"]["gpu"], dict(commands=2, gpu_sum_ns=400, first_commit_ns=100,
                                                    first_commit_to_gpu_ns=100))
        self.assertEqual(report["map"]["source"]["read_bytes"], 300)
        self.assertEqual(report["other"]["source"]["copied_bytes"], 300)
        self.assertEqual(report["stages_ns"]["total_lru_miss"], 2000)
        self.assertNotIn("private", json.dumps(report))
        r = record("other")
        r.update(scope="map", copied_bytes=0, copied_calls=0, region_bytes=300, region_calls=2)
        r["region_wrap"].update(attempts=1, requested_bytes=600, wrapped_bytes=1024, wall_ns=10)
        self.assertEqual(mu.summarize([line(r), other])["map"]["source"]["wrapped_bytes"], 1024)

    def test_rejects_bad_commands_and_accounting(self):
        for changes in (dict(status=5), dict(status=-1), dict(commit_ns=201), dict(gpu_end_ns=200),
                        dict(gpu_end_ns=901), dict(payload_bytes=0), dict(payload_bytes=True), dict(extra=1)):
            r = record()
            r["commands"][0].update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                mu.summarize([line(r), line(record("other"))])
        for key, value in (("failed", 1), ("upload_failed", True), ("pending", 1), ("read_failed", True),
                           ("texture_failures", 1), ("read_bytes", 301), ("gpu_sum_ns", 401), ("read_ns", -1),
                           ("read_staging_peak_bytes", 64 << 20), ("archive_hit", 1), ("first_commit_ns", 1),
                           ("commands", []), ("slice_wrap", {}), ("read_calls", 2**64)):
            with self.subTest(key=key), self.assertRaises(ValueError):
                mu.summarize([line(dict(record(), **{key: value})), line(record("other"))])

    def test_rejects_partial_or_mixed_launches(self):
        first, last = line(record()), line(record("other"))
        missing = record()
        del missing["read_ns"]
        for bad in ([], [first], [last, first], [first, last, first], [first, last.rstrip()],
                    [line(missing), last], [first, last, *stages()[:-1]],
                    [first.replace(b'"scope":', b'"scope":"map","scope":'), last],
                    [first, last, *stages(), line(dict(stage="private", start_ns=1, end_ns=2), mu.STAGE)]):
            with self.assertRaises(ValueError):
                mu.summarize(bad)

    def test_cli_never_echoes_private_log_or_path(self):
        for path in ("-", "/private/missing-file"):
            stderr = io.StringIO()
            with patch.object(sys, "argv", ["metal_uploads.py", path]), redirect_stderr(stderr), \
                    patch.object(sys, "stdin", io.TextIOWrapper(io.BytesIO(mu.UPLOAD + b" private\n"))), \
                    patch("builtins.open", side_effect=OSError("private")), self.assertRaises(SystemExit):
                mu.main()
            self.assertNotIn("private", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
