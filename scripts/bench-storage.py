#!/usr/bin/env python3
"""Isolated storage benchmark for Deadeye DE #20.

Uses ONLY private temporary DEADEYE_HOME directories (never touches
~/Library/Application Support/Deadeye or purges OS caches).

Fresh-copy inputs are explicitly labeled as a **cold-read proxy** because
unprivileged runs cannot establish purged OS page caches.

Measures for 0, 1,000, and 10,000 synthetic SQLite catalog rows:
  - Catalog load (cold-read proxy vs resident)
  - Batch upsert/apply (new, duplicate relocated, mixed)
  - Point lookup by digest and MAX(reviewed) query
  - PRAGMA integrity_check & foreign_key_check
  - Notes / favorites / review-position preservation & duplicate identity
  - Peak RSS (bytes)
"""

import argparse
import hashlib
import json
import os
import resource
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time

APP_ID = 0x44455945
SCHEMA_VERSION = 4

SCHEMA_SQL = """
CREATE TABLE matches (
    digest TEXT PRIMARY KEY NOT NULL, path TEXT NOT NULL,
    bytes INTEGER NOT NULL, mtime INTEGER NOT NULL, map TEXT NOT NULL,
    team_a TEXT NOT NULL, team_b TEXT NOT NULL, score_a INTEGER NOT NULL,
    score_b INTEGER NOT NULL, rounds INTEGER NOT NULL, players TEXT NOT NULL,
    favorite INTEGER NOT NULL DEFAULT 0, tick INTEGER NOT NULL DEFAULT 0,
    player TEXT NOT NULL DEFAULT '0', reviewed INTEGER NOT NULL DEFAULT 0,
    round_seconds INTEGER NOT NULL DEFAULT 0,
    bomb_seconds INTEGER NOT NULL DEFAULT 0,
    partial INTEGER NOT NULL DEFAULT 1,
    build INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX matches_by_review ON matches(reviewed);
CREATE TABLE notes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    digest TEXT NOT NULL REFERENCES matches(digest),
    tick INTEGER NOT NULL, player TEXT NOT NULL, round_no INTEGER NOT NULL,
    body TEXT NOT NULL, player_name TEXT NOT NULL DEFAULT ''
);
CREATE INDEX notes_by_match ON notes(digest);
CREATE TABLE settings (name TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL);
PRAGMA application_id=0x44455945;
PRAGMA user_version=4;
"""

MAPS = ["de_mirage", "de_nuke", "de_inferno", "de_ancient", "de_anubis"]


def synth_key(i: int) -> str:
    return f"{i:048x}"


def open_db(path: str) -> sqlite3.Connection:
    conn = sqlite3.connect(path)
    conn.execute("PRAGMA foreign_keys=ON")
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=FULL")
    return conn


def seed_db(path: str, count: int) -> None:
    conn = open_db(path)
    conn.executescript(SCHEMA_SQL)
    if count > 0:
        rows = []
        notes = []
        for i in range(count):
            k = synth_key(i)
            m = MAPS[i % len(MAPS)]
            rows.append((
                k,
                f"matches/season-{i % 20}/qualifier-{i}.dem",
                120_000_000 + (i % 1000) * 1024,
                1672531200 + ((i * 717) % max(count, 1)),
                m,
                "Azure",
                "Golden",
                13,
                (i % 12),
                13 + (i % 12),
                "Sable North Reed Kite Dawn Copper Aspen Vale Moss Wave",
                1 if (i % 10 == 0) else 0,
                100 + (i % 5000),
                str(76561198000000000 + (i % 100)),
                i + 1 if (i % 20 == 0) else 0,
                115,
                40,
                0,
                14000 + (i % 100),
            ))
            if i % 5 == 0:
                notes.append((k, 250 + (i % 1000), str(76561198000000000 + (i % 100)), 1 + (i % 24), "Check trade timing", "Sable"))
        with conn:
            conn.executemany(
                """INSERT INTO matches (
                    digest, path, bytes, mtime, map, team_a, team_b, score_a, score_b,
                    rounds, players, favorite, tick, player, reviewed,
                    round_seconds, bomb_seconds, partial, build
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                rows,
            )
            if notes:
                conn.executemany(
                    "INSERT INTO notes (digest, tick, player, round_no, body, player_name) VALUES (?,?,?,?,?,?)",
                    notes,
                )
            conn.execute("INSERT INTO settings (name, value) VALUES ('radar', 'default')")
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.close()


def summary_ms(samples_ns: list[int]) -> dict:
    ms = sorted(s / 1_000_000.0 for s in samples_ns)
    p95_idx = min(len(ms) - 1, max(0, int(round(0.95 * (len(ms) - 1)))))
    return {
        "runs": len(ms),
        "min_ms": round(ms[0], 3),
        "median_ms": round(statistics.median(ms), 3),
        "p95_ms": round(ms[p95_idx], 3),
        "max_ms": round(ms[-1], 3),
    }


def load_catalog_sql(conn: sqlite3.Connection) -> tuple[int, int, int]:
    matches = conn.execute(
        """SELECT digest, path, bytes, mtime, map, team_a, team_b, score_a, score_b,
                  rounds, players, favorite, tick, player, reviewed,
                  round_seconds, bomb_seconds, partial, build
           FROM matches ORDER BY rowid DESC"""
    ).fetchall()
    notes = conn.execute(
        "SELECT id, digest, tick, player, round_no, body, player_name FROM notes ORDER BY id DESC"
    ).fetchall()
    settings = conn.execute("SELECT name, value FROM settings").fetchall()
    return len(matches), len(notes), len(settings)


def upsert_batch_sql(conn: sqlite3.Connection, entries: list[tuple]) -> list[tuple]:
    returned = []
    conn.execute("BEGIN IMMEDIATE")
    try:
        for e in entries:
            row = conn.execute(
                """INSERT INTO matches (
                    digest, path, bytes, mtime, map, team_a, team_b, score_a, score_b, rounds,
                    players, round_seconds, bomb_seconds, partial, favorite, tick, player, build
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(digest) DO UPDATE SET
                    path=excluded.path, bytes=excluded.bytes, mtime=excluded.mtime,
                    map=excluded.map, team_a=excluded.team_a, team_b=excluded.team_b,
                    score_a=excluded.score_a, score_b=excluded.score_b, rounds=excluded.rounds,
                    players=excluded.players, round_seconds=excluded.round_seconds,
                    bomb_seconds=excluded.bomb_seconds, partial=excluded.partial, build=excluded.build
                RETURNING digest, path, bytes, mtime, map, team_a, team_b, score_a, score_b,
                          rounds, players, favorite, tick, player, reviewed,
                          round_seconds, bomb_seconds, partial, build""",
                e,
            ).fetchone()
            assert row is not None
            returned.append(row)
        conn.execute("COMMIT")
    except Exception:
        conn.execute("ROLLBACK")
        raise
    return returned


def make_entry(key: str, path: str, map_name: str = "de_mirage") -> tuple:
    return (
        key, path, 123456, 1700000000, map_name, "Azure", "Golden", 13, 11, 24,
        "Sable North", 115, 40, 0, 0, 0, "0", 14050,
    )


def verify_preservation(db_path: str, count: int) -> dict:
    """Verify notes, favorites, review position, duplicate identity, and integrity."""
    conn = open_db(db_path)
    target_key = synth_key(0) if count > 0 else synth_key(999999)
    if count == 0:
        upsert_batch_sql(conn, [make_entry(target_key, "orig.dem")])
    conn.execute("UPDATE matches SET favorite=1, tick=4321, player='76561198000000042', reviewed=999999 WHERE digest=?", (target_key,))
    conn.execute(
        "INSERT INTO notes (digest, tick, player, round_no, body, player_name) VALUES (?,?,?,?,?,?)",
        (target_key, 4320, "76561198000000042", 5, "Preserve me", "Tähti"),
    )
    conn.commit()
    notes_before = conn.execute("SELECT COUNT(*) FROM notes WHERE digest=?", (target_key,)).fetchone()[0]
    matches_before = conn.execute("SELECT COUNT(*) FROM matches").fetchone()[0]

    # Relocated duplicate upsert must preserve favorite, tick, player, reviewed, notes
    upsert_batch_sql(conn, [make_entry(target_key, "relocated/renamed.dem")])

    row = conn.execute(
        "SELECT path, favorite, tick, player, reviewed FROM matches WHERE digest=?", (target_key,)
    ).fetchone()
    notes_after = conn.execute("SELECT COUNT(*) FROM notes WHERE digest=?", (target_key,)).fetchone()[0]
    matches_after = conn.execute("SELECT COUNT(*) FROM matches").fetchone()[0]
    integrity = conn.execute("PRAGMA integrity_check").fetchone()[0]
    fk_issues = conn.execute("PRAGMA foreign_key_check").fetchall()
    conn.close()

    assert row == ("relocated/renamed.dem", 1, 4321, "76561198000000042", 999999), f"state lost: {row}"
    assert notes_after == notes_before, f"notes mismatch: {notes_before} vs {notes_after}"
    assert matches_after == matches_before, f"duplicate row created: {matches_before} vs {matches_after}"
    assert integrity == "ok", f"integrity_check failed: {integrity}"
    assert fk_issues == [], f"foreign_key_check failed: {fk_issues}"

    return {
        "integrity_check": integrity,
        "foreign_key_issues": len(fk_issues),
        "duplicate_identity_preserved": True,
        "favorite_preserved": True,
        "review_position_preserved": True,
        "notes_preserved": True,
        "notes_count_for_target": notes_after,
    }


def bench_size(count: int, runs: int, temp_root: str) -> dict:
    seed_dir = os.path.join(temp_root, f"seed-{count}")
    os.makedirs(seed_dir, exist_ok=True)
    seed_db_path = os.path.join(seed_dir, "library.sqlite3")
    seed_db(seed_db_path, count)
    db_bytes = os.path.getsize(seed_db_path)

    # 1. Cold-read proxy: fresh file copy per timed pass (NOT purged OS cache)
    cold_load_ns = []
    for r in range(runs + 1):  # 1 warmup + runs timed
        pass_dir = os.path.join(temp_root, f"cold-{count}-{r}")
        os.makedirs(pass_dir, exist_ok=True)
        dst = os.path.join(pass_dir, "library.sqlite3")
        shutil.copy2(seed_db_path, dst)
        t0 = time.perf_counter_ns()
        conn = open_db(dst)
        m_cnt, n_cnt, s_cnt = load_catalog_sql(conn)
        conn.close()
        dt = time.perf_counter_ns() - t0
        assert m_cnt == count
        if r > 0:
            cold_load_ns.append(dt)

    # 2. Resident load (same DB file, already read)
    warm_dir = os.path.join(temp_root, f"warm-{count}")
    os.makedirs(warm_dir, exist_ok=True)
    warm_db = os.path.join(warm_dir, "library.sqlite3")
    shutil.copy2(seed_db_path, warm_db)
    conn = open_db(warm_db)
    load_catalog_sql(conn)  # warmup
    warm_load_ns = []
    for _ in range(runs):
        t0 = time.perf_counter_ns()
        m_cnt, _, _ = load_catalog_sql(conn)
        dt = time.perf_counter_ns() - t0
        assert m_cnt == count
        warm_load_ns.append(dt)

    # 3. Lookup & MAX(reviewed)
    lookup_key = synth_key(count // 2) if count > 0 else synth_key(0)
    lookup_ns = []
    max_rev_ns = []
    for _ in range(runs):
        t0 = time.perf_counter_ns()
        _ = conn.execute("SELECT rowid FROM matches WHERE digest=?", (lookup_key,)).fetchone()
        lookup_ns.append(time.perf_counter_ns() - t0)
        t0 = time.perf_counter_ns()
        _ = conn.execute("SELECT MAX(reviewed) FROM matches").fetchone()
        max_rev_ns.append(time.perf_counter_ns() - t0)

    # 4. Integrity check
    integrity_ns = []
    for _ in range(runs):
        t0 = time.perf_counter_ns()
        res = conn.execute("PRAGMA integrity_check").fetchone()[0]
        integrity_ns.append(time.perf_counter_ns() - t0)
        assert res == "ok"

    # 5. Upsert/apply (1 new, 25 new batch, 1 relocated duplicate)
    upsert_1_ns = []
    upsert_25_ns = []
    upsert_dup_ns = []
    for r in range(runs + 1):
        new_one = [make_entry(synth_key(1_000_000 + r), f"new/one-{r}.dem")]
        t0 = time.perf_counter_ns()
        upsert_batch_sql(conn, new_one)
        dt1 = time.perf_counter_ns() - t0

        batch_25 = [make_entry(synth_key(2_000_000 + r * 25 + j), f"new/batch-{r}-{j}.dem") for j in range(25)]
        t0 = time.perf_counter_ns()
        upsert_batch_sql(conn, batch_25)
        dt25 = time.perf_counter_ns() - t0

        dup_key = synth_key(0) if count > 0 else synth_key(1_000_000 + r)
        dup_one = [make_entry(dup_key, f"moved/dup-{r}.dem")]
        t0 = time.perf_counter_ns()
        upsert_batch_sql(conn, dup_one)
        dt_dup = time.perf_counter_ns() - t0

        if r > 0:
            upsert_1_ns.append(dt1)
            upsert_25_ns.append(dt25)
            upsert_dup_ns.append(dt_dup)
    conn.close()

    # 6. Preservation & integrity verification on a fresh copy
    verify_dir = os.path.join(temp_root, f"verify-{count}")
    os.makedirs(verify_dir, exist_ok=True)
    verify_db = os.path.join(verify_dir, "library.sqlite3")
    shutil.copy2(seed_db_path, verify_db)
    preservation = verify_preservation(verify_db, count)

    return {
        "rows": count,
        "db_bytes": db_bytes,
        "cold_proxy_load": summary_ms(cold_load_ns),
        "resident_load": summary_ms(warm_load_ns),
        "point_lookup": summary_ms(lookup_ns),
        "max_reviewed_query": summary_ms(max_rev_ns),
        "integrity_check": summary_ms(integrity_ns),
        "upsert_1_new": summary_ms(upsert_1_ns),
        "upsert_25_new": summary_ms(upsert_25_ns),
        "upsert_1_relocated_dup": summary_ms(upsert_dup_ns),
        "preservation": preservation,
    }


def run_blood_bench(repo_root: str, rows: int) -> dict:
    """Run app/library_tests.blood scale benchmark with DEADEYE_LIBRARY_BENCH."""
    env = os.environ.copy()
    env["DEADEYE_LIBRARY_BENCH"] = str(rows)
    with tempfile.TemporaryDirectory(prefix=f"deadeye-home-{rows}-") as deadeye_home:
        env["DEADEYE_HOME"] = deadeye_home
        cmd = [
            "blood", "test", "app/library_tests.blood",
            "-k", "library scale and persistent cursor",
            "--release", "--show-output",
        ]
        t0 = time.perf_counter_ns()
        proc = subprocess.run(cmd, cwd=repo_root, env=env, capture_output=True, text=True)
        wall_ms = (time.perf_counter_ns() - t0) / 1_000_000.0
        max_rss_bytes = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        return {
            "rows": rows,
            "returncode": proc.returncode,
            "wall_ms": round(wall_ms, 1),
            "children_max_rss_bytes": max_rss_bytes,
            "stdout": proc.stdout.strip(),
            "stderr": proc.stderr.strip(),
        }


def main() -> int:
    parser = argparse.ArgumentParser(description="Isolated Deadeye storage benchmark (DE #20)")
    parser.add_argument("--runs", type=int, default=5, help="Timed passes per condition (after 1 warmup)")
    parser.add_argument("--sizes", default="0,1000,10000", help="Comma-separated synthetic catalog sizes")
    parser.add_argument("--json", action="store_true", help="Emit JSON output")
    parser.add_argument("--blood-bench", action="store_true", help="Also run Blood library_tests scale benchmark")
    args = parser.parse_args()

    sizes = [int(x.strip()) for x in args.sizes.split(",") if x.strip()]
    repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))

    with tempfile.TemporaryDirectory(prefix="deadeye-storage-bench-") as temp_root:
        os.environ["DEADEYE_HOME"] = os.path.join(temp_root, "isolated-home")
        results = {
            "label": "DE #20 synthetic SQLite catalog benchmark (fresh copies are a cold-read proxy; OS caches NOT purged)",
            "data_kind": "synthetic rows only (no real recordings)",
            "runs_per_condition": args.runs,
            "warmup_passes": 1,
            "self_max_rss_bytes": None,
            "sizes": [bench_size(n, args.runs, temp_root) for n in sizes],
        }
        results["self_max_rss_bytes"] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        if args.blood_bench:
            results["blood_scale_bench"] = [
                run_blood_bench(repo_root, n) for n in sizes if n >= 2
            ]

    if args.json:
        print(json.dumps(results, indent=2))
        return 0

    print(results["label"])
    print(f"Data: {results['data_kind']} | Warmup: 1 | Timed passes: {args.runs}")
    print(f"Python process peak RSS: {results['self_max_rss_bytes'] / (1024 * 1024):.1f} MiB")
    print()
    hdr = f"{'Rows':>6} {'DB KiB':>8} {'ColdProxy':>10} {'Resident':>10} {'Lookup':>9} {'MaxRev':>9} {'IntegChk':>10} {'Upsert1':>9} {'Upsert25':>10} {'UpsertDup':>10}"
    print(hdr)
    print("-" * len(hdr))
    for s in results["sizes"]:
        print(
            f"{s['rows']:>6} {s['db_bytes'] / 1024:>8.1f} "
            f"{s['cold_proxy_load']['median_ms']:>8.2f}ms "
            f"{s['resident_load']['median_ms']:>8.2f}ms "
            f"{s['point_lookup']['median_ms']:>7.3f}ms "
            f"{s['max_reviewed_query']['median_ms']:>7.3f}ms "
            f"{s['integrity_check']['median_ms']:>8.2f}ms "
            f"{s['upsert_1_new']['median_ms']:>7.2f}ms "
            f"{s['upsert_25_new']['median_ms']:>8.2f}ms "
            f"{s['upsert_1_relocated_dup']['median_ms']:>8.2f}ms"
        )
    print()
    for s in results["sizes"]:
        p = s["preservation"]
        print(f"Integrity & state [{s['rows']:>5} rows]: integrity={p['integrity_check']}, fk_issues={p['foreign_key_issues']}, dup_id=ok, fav=ok, resume=ok, notes=ok")

    if "blood_scale_bench" in results:
        print()
        print("Blood app/library_tests.blood scale benchmark:")
        for b in results["blood_scale_bench"]:
            print(f"  rows={b['rows']} rc={b['returncode']} wall={b['wall_ms']}ms max_rss={b['children_max_rss_bytes'] / (1024 * 1024):.1f}MiB")
            if b["stdout"]:
                print(f"    {b['stdout']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
