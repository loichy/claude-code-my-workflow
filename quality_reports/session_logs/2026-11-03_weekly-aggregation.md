# Session Log — 2026-11-03 — ISO-week aggregation, Parquet outputs, stage 05 rebuild

## Goal

Implement `quality_reports/plans/declarative-swimming-oasis.md` (APPROVED 2026-11-03): weekly (ISO
8601) frequency in normals (02), series (03), spatial aggregates (04) and a rebuilt wide-table
stage 05; Parquet for `data/final/` outputs. Local tests on 2020–2025.

## Context at session start

- Resumed from 2026-09-14 (growing seasons / postal codes / chunked spatial agg). User added
  2020–2025 ERA5-Land source data and set `02_WeatherNormals.R` to 2020–2025 (ran at 13:44; file
  saved again at 15:32 — not known whether that later edit matters; outputs may predate it).
- User decisions: ISO weeks (prices from Réseau national des marchés keyed by ISO week Monday);
  yearly-only variables stay yearly; 05 = unit × period rows per level × frequency; Parquet for
  final outputs only.
- Found: existing `05_Join_Prepared_Data.R` is legacy and destructive (overwrites every `.rds` in
  `data/prepared/`). Will be rewritten, not run.
- Found, not fixed: `03_Time_Aggreg.R:253–256` takes PREC0.90P… thresholds from the January
  monthly normals row via `slice(1)`.

## Progress

- Set 03/04 dates to 2020–2025 / reference 2020–2025 (working test values).
- Started baseline run of unchanged 03 → 04 (logs in `C:/era5bl/`) for the differential check.
  Baseline 03 OK (20 min); outputs copied to `C:/era5bl/`.
- **Plan revision 1** (memory at server scale, see plan): weekly tables saved as separate 03 files;
  04/05 write year-partitioned Parquet datasets, one frequency/year at a time; 04 drops all-NA
  value columns per frequency (they were becoming 0s).
- Pre-existing, found, not fixed: (a) 2020–2025 reference starts in a leap year, so 02's
  rolling-percentile doy→(month, day) lookup already contains 29 Feb, and 03 adds its synthetic
  29 Feb rows again → `many-to-many` warning and duplicated 29 Feb daily temperature rows in this
  test (production references 1971/1970 are not leap years — not affected there). (b) 02's
  normals `bin_counts()` averages bin-days only over years where the bin is non-empty (rows with 0
  days are absent before `mean`). Weekly normals follow the same logic, for consistency.
- `pacman::p_load` in every stage tries to install `devtools` (not installed on this PC); harmless
  warning, pre-existing.
- Implemented: `add_iso_week_cols_dt()`; weekly blocks in both normals functions; new
  `spatial_agg_era5()` loop; `join_spatial_outputs()`; 02 weekly DD normals; 03 sections 4f / 4-ter
  + weekly saves + `week` excluded from normals renames; 05 rewritten (legacy copy at
  `C:/era5bl/05_Join_Prepared_Data_legacy.R`); knowledge base + CLAUDE.md. All parse clean.
- Baseline old-code 04 on 2020–2025 was **stopped by Claude Code for low memory** (old 04 held
  ~17 GB of 31 GB on communes × temperature; only communes × precipitation finished). Not restarted.
  User chose a one-year 2023 test instead; the 14 Sep 2023 outputs (old code, same inputs) served as
  the baseline (backed up to `C:/era5bl/b2023/`).
- Bug found during the test and fixed: 05 defined `dir$wide` before `source("00_Functions.R")`,
  which rebuilds `dir` → arrow "x is not a string". Moved after the source. Also made
  `add_iso_week_cols_dt()` return invisibly (it auto-printed 2.4 M rows into the 02 log).
- **2023 test results (02 12 min, 03 3 min, 04 23 min, 05 6 min) — all checks PASS:**
  - 02: non-weekly normals identical to 14 Sep (max|diff| 0) for temperature, precipitation, DD;
    weekly rows for weeks 1–52; bins sum to 7, wet + dry = 7.
  - 03: main temperature/precipitation files identical to 14 Sep; weekly files ISO year 2023, weeks
    1–52 (2022-W52 containing 1 Jan dropped as incomplete); `week_start == iso_week_to_date()` on every
    row; bins sum to 7; wet + dry = 7; spells ≤ 7; late-frost weekly sums == yearly counts (6,561
    cells, 2,403 events); ISO week 1 recomputed from the raw tmin files: max|diff| 0.
  - 04: all 24 yearly/quarterly/monthly outputs × 4 levels identical to 14 Sep on every common
    column (max|diff| 0, no NA/char mismatch); the dropped columns (379 temperature / 10
    precipitation, all-NA at that freq) were **all 0** in the old files — confirms the bogus-zero
    issue. Weekly: all units × 52 weeks at every level (communes 34,955, codes postaux 5,876,
    PRA 712, RA 540).
  - 05: 16 tables; weekly = units × 52 rows, unique unit × week, 302 cols; mock price table merges
    on (unit_id, week_start).
- **Size — goes against the plan's premise:** Parquet (zstd) is *not* smaller than .rds for this
  data: communes monthly temperature 373 MB (zstd, single file) / 352 MB (zstd 19) vs 332 MB .rds.
  Only float32 storage helps (237 MB, max abs error 1.9e-6 °C) — a precision decision left to the
  user. Parquet's gain here is column/row-selective reading, not disk size.
- Quality scores (run from `script/`): 02 90, 03/04/05 100; 00 "blocked" by 10 hardcoded-path flags,
  all the documented false positive (regex strings with `\`; 1 of 10 is new code, same pattern).
  Run from the repo root the checker cannot open the file (known path bug).
- Backtest FAILED on template-infrastructure gates only (broken links to deleted Preambles/Quarto
  template files, untracked/unqualified hooks in ledger-coverage, git-guardrail hook battery on
  Windows, expired model-versions stamp). No failing gate concerns files touched this session.
- Dates reverted to 2020–2025 in 02–05. `data/prepared/*2023_2023*` normals/series now hold the new
  (weekly-capable) versions; old copies in `C:/era5bl/b2023/`. The 2020–2025 weather files in
  `data/prepared/` are from the OLD 03 (no weekly files) — re-run 03 before a local 2020–2025 04.

## Open / next
- User: install `arrow` on the Mac server; run 02→05 on 1970–2025 there.
- User decisions pending: float32 storage; PREC thresholds from January normals (03:253–256);
  02 bin-count averaging over non-empty years; leap-year-start reference duplicates 29 Feb.
- No commit made.

## Round 2 (same day): four fixes + float32, approved by the user

- Found while answering the user: **precipitation is converted to mm at download
  (`00_Functions.R:307`) but wet-day thresholds were still in metres** (0.001/0.010/0.020) →
  "wet day" meant ≥0.001 mm (28 wet days in January). Fixed to 1/10/20 mm in
  `00_Functions.R:819–823` and `03_Time_Aggreg.R:890–894` (user decision).
- R90p/R95p/R99p thresholds now taken from the **yearly** normals row (`03_Time_Aggreg.R:253`,
  `filter(freq == "yearly")` + uniqueness assert) instead of `slice(1)` (= January monthly).
- Bin-count normals: mean taken with absent years counted as 0 (sum / n_years — identical to an
  explicit zero-fill, unit-tested: max diff 0), `00_Functions.R` `bin_counts()`.
- Leap year: percentile targets labelled from a fixed non-leap calendar; 29 Feb observations enter
  the windows containing 28 Feb (unit-tested on synthetic data).
- float32 storage for value columns in 04/05 (`as_float32_table()`); user accepted after the
  measured loss (relative ≤ 6e-8).
- User preference saved to auto memory: always give file:line + explanation + evidence for a
  suspected defect before fixing.
- Test 2023–2024 (reference and series, includes leap 2024): 02 (18 min) and 03 (8 min) done;
  03 peak R memory ~30 GB. **04 stopped by Claude Code for low memory** during communes × weekly
  temperature; not restarted. Checks on 02/03 outputs all PASS: 365 percentile targets with 31 Dec;
  no many-to-many; Feb 2024 = 29 days, Feb 2023 = 28; monthly bins sum to days-in-month (Feb 28.5),
  quarterly, weekly 7, historical 365.5; wet days ~11–14/month, ≥10 mm ~2–5, wet + dry = days in
  year; yearly R90p/R95p/R99p recomputed from raw daily data with yearly thresholds: max diff 0.
- Pending: 04/05 run (float32 checks); dates are still on the 2023–2024 test values.


## Round 3 (same day): memory-bounded 02 / 03 / 04 (plan `2026-11-03_memory-bounded-pipeline.md`)

- User asked whether memory is a real issue at 1970–2025 (Mac M3 Ultra, 32 cores; RAM not
  stated, sized for ≥96 GB). Measured + scaled: yes — 03 holds all daily data (several hundred
  GB), 04 reads whole 03 files (~45–67 GB + copy), 02 percentile join copies daily rows 15×
  (~130 GB/statistic for the 1971–2000 reference).
- Done: 04 chunk results column-bound (alignment asserted) instead of `Reduce(merge)`; 03 runs
  year by year (Dec yr-1 … Jan yr+1 read for ISO weeks), writes `weather_*_<tag>/<year>.rds`;
  04 reads one year file at a time, column set per frequency decided over all years (pass 1);
  02 reads daily files once and computes per block of 500 contiguous cells.
- Found while doing it: 03's monthly/quarterly/yearly `bin_counts()` had no missing-bin fill
  (weekly and 02 had one) — per year, a bin absent in all of France (e.g. no day ≥35 °C) would
  make `setnames()` stop. Added the same fill (0L); identical to the full-period output.
- 2023–2024 test: 02 (983 s, peak 4.3 GB, 14 blocks) and 03 (427 s, peak 16.7 GB vs ~30 GB
  before): all 8 normals files and all 4 tables **identical to the previous code (max |diff| 0)**.
- 04: exit 0, 48 min, peak 14.1 GB (stopped for low memory before this change); all 32 outputs.
  05: 16 wide tables, peak 14.9 GB (its watcher shell was reaped by Claude Code, the R process
  itself ran to completion untouched).
- Checks: 119 value columns float32, keys untouched; 05 communes weekly 34,955 x 104 rows, unique;
  2024 ISO weeks 1-52, last 23 Dec. 04 communes monthly 2023 vs the earlier 2023-only double run:
  equal within float32 (max rel 6e-8) everywhere except **December daily_mean / DD**: the sine
  interpolation of 31 Dec uses the next day's tmin (`00_Functions.R:2044-2045`, falls back to
  the same day when absent) -- the 2023-only run had no 1 Jan 2024. Expected; the per-year 03
  reads January of yr+1 so it matches a full-period run (confirmed by the exact 03 match).
- Dates reverted to 2020-2025 in 02-05. Quality: 02 90, 03/04/05 100, 00 blocked by 9
  false-positive regex "paths" (no real path). No commit.

---
**Context compaction (auto) at 20:18**
Check git log and quality_reports/plans/ for current state.
