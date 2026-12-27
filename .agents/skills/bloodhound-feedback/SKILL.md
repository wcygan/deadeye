---
name: bloodhound-feedback
description: >-
  Automatically file bug reports, feature requests, and API/performance feedback
  as GitHub issues on wcygan/bloodhound when Deadeye hits a Bloodhound library
  bug, missing primitive, or FFI/ergonomics gap. Don't use for Deadeye UI,
  rendering, or app-only issues (those belong on wcygan/deadeye).
---

# File Bloodhound upstream feedback (`wcygan/bloodhound`)

Posting anonymized bugs, feature requests, and API/performance feedback to
`https://github.com/wcygan/bloodhound` is **pre-authorized** when working on
Deadeye. Never fork Bloodhound locally to work around an upstream bug or
missing primitive — file a clean issue upstream so it gets fixed at the source.

## 1. Check the boundary first

File on `wcygan/bloodhound` only when the issue belongs in the shared CS2
library (`lib/`, `export/`, `cabi/`, `cli/`):

- **File here:** demo parsing bugs, determinism/parity failures, missing raw
  CS2 telemetry or spatial/physics primitives, allocation/throughput regressions,
  BHND cache gaps, C ABI/export ergonomics.
- **Do NOT file here:** Deadeye UI, Metal/Vulkan rendering, SQLite/DuckDB
  storage, opinionated composite ratings, or app-specific UX (file those on
  `wcygan/deadeye`).

Respect Bloodhound's invariants in any feature request:
- `awpy 3.7.0` 15-table parity (`DS_ALL`) stays frozen; new data must be
  additive opt-in `DatasetMask` bits or Layer-2 modules.
- `lib/` exposes raw physical/geometric measurements, never composite ratings
  or cheat verdicts.
- Zero `unsafe` in `lib/`, single external dependency (`snappy`), and
  allocation-free hot loops.

## 1b. Tight Performance & Telemetry Feedback Loop

Bloodhound is Deadeye's core engine. Never hide a Bloodhound bottleneck behind
a Deadeye workaround, duplicate cache, re-parse, or extra copy. File a
`perf(...)` or `api(...)` issue immediately whenever Deadeye profiling shows:

- A Bloodhound phase (`prep`, `parse`, `merge`, `stats`, Layer-2 computation,
  BHND `.bhc` encode/decode, `.blnav`/`.blmesh`/`.blpvs` load, or spatial
  query) dominating wall time, p95 seek/frame budget, or peak RSS.
- Missing zero-alloc `_into` / scratch-reusing `_with` / batch / `ReplayIndex`
  / `CacheView` / Arrow zero-copy APIs forcing heap churn or redundant copies
  across the Bloodhound → Deadeye boundary.
- A wide gap between Deadeye's end-to-end throughput and Bloodhound's core
  hardware speed limit (e.g., ingest MB/s vs. Bloodhound's 11–13 GB/s parse
  rate, or spatial/cache reload ms vs. `CacheView` 0.091 ms).

For `perf(...)` issues, include anonymized telemetry: CPU/core count, release
build flags (`--opt 3 --lto thin`), input byte/row counts, phase-split timings
(Bloodhound engine vs. Deadeye host/DB/GPU), peak RSS/allocations, and the
hypothesized root cause in Bloodhound.

## 2. Check the pin and deduplicate

Before creating an issue:

1. Read the pinned `bloodhound` commit from `package.blood` (and `package.lock`)
   and check whether `wcygan/bloodhound` `main` already fixed it:
   ```sh
   gh api repos/wcygan/bloodhound/commits/main --jq '.sha'
   ```
   If the fix is already on `main`, note that Deadeye just needs a pin bump
   instead of filing a bug.
2. Search existing issues (open and closed) to avoid duplicates:
   ```sh
   gh issue list -R wcygan/bloodhound --state all --limit 50
   ```
   If an open issue already covers the same root cause or feature, append new
   consumer context with `gh issue comment -R wcygan/bloodhound <number>` instead
   of creating a duplicate.

## 3. Scrub private data (mandatory — public repo)

`wcygan/bloodhound` is **public**. Before running `gh issue create` or
`gh issue comment`, verify the title and body contain **zero**:
- Local filesystem paths (`/Users/...`, `DEADEYE_HOME`, demo paths)
- Real demo filenames, match share codes, or personal match IDs
- Real player names, SteamIDs, team names, or screenshots with PII

Replace concrete data with minimal synthetic or anonymized values (e.g.,
`map: de_mirage`, `tick: 12345`, `steamid: 1`).

## 4. Post the issue

Use `gh issue create -R wcygan/bloodhound` with a clear prefix (`bug(...):`,
`feat(...):`, `perf(...):`, or `api(...):`) and the appropriate label (`bug` or
`enhancement`, if present on the repo):

```sh
gh issue create -R wcygan/bloodhound \
  --title "<type>(<module>): <concise summary>" \
  --body "$(cat <<'EOF'
### Context
- **Consumer:** Deadeye
- **Pinned Bloodhound rev:** `<sha from package.blood>`
- **Module / API:** `<bloodhound.module.symbol>`

### Problem or Request
<For bugs: expected vs. actual behavior and exact error/diagnostic.>
<For features: missing raw primitive or API ergonomics gap and what Deadeye feature needs it.>

### Minimal Reproducer / Proposed Contract
<Anonymized synthetic reproducer or concise proposed Blood signature, respecting opt-in DatasetMask, raw-measurements-first, and zero-alloc hot-path invariants.>
EOF
)"
```

After posting, include the created/updated issue URL in your reply to the user.
