# Plan — ISO-week temporal aggregation, Parquet outputs, rebuilt stage 05

**Status:** COMPLETED (2026-11-03) — verified on a 2023 one-year test (user choice after the 2020–2025 baseline was stopped for low memory); see `quality_reports/session_logs/2026-11-03_weekly-aggregation.md`.
**Date:** 2026-11-03

## Context

The user has weekly price data (Réseau national des marchés) keyed by ISO 8601 week, identified by
the Monday of the week (`iso_week_to_date()`). They want every existing monthly/quarterly variable
also available at **weekly** frequency — normals (02), observation series joined to normals (03),
spatial aggregates at all 4 levels (04), and one wide table per level (05) — so the weather can be
merged with prices on (unit, week). Yearly-by-nature variables (growing-season windows/DD/precip,
GSL, late-frost intensity) stay yearly. Weekly outputs are ~4.3× monthly in rows, so final outputs
move to **Parquet** (user choice). Tests run locally on 2020–2025; the user runs 1970–2025 on the
remote server.

Decisions confirmed with the user: ISO 8601 weeks; yearly-only variables stay yearly; stage 05 =
one table per level × frequency with unit × period rows; Parquet for `data/final/` + stage-05
outputs, prepared intermediates stay `.rds`.

## Revision 1 (2026-11-03, during implementation — memory at server scale)

Sizing for the 1970–2025 server run: weekly × communes ≈ 34,955 units × ~2,900 weeks × 3
statistics ≈ 300 M rows. Two changes so it fits:

1. **03 saves weekly tables as separate prepared files**
   (`weather_temperature_weekly_<period>_reference_<ref>.rds`, same for precipitation) instead of
   binding them into the yearly/quarterly/monthly table — otherwise every weekly row carries the
   ~400 yearly-only growing-season columns as NA (≈230 GB at 03 for 1970–2025). The existing 03
   files are then unchanged in content (clean differential check).
2. **04/05 write Parquet *datasets* partitioned by year** (`<name>/year=YYYY/part-0.parquet`) and
   process one year at a time per frequency, so peak memory is one year regardless of period length.
   Read back with `arrow::open_dataset(path)` (or DuckDB `read_parquet('<name>/*/*.parquet',
   hive_partitioning = true)`).
3. 04 drops value columns that are **entirely NA for a frequency** before aggregating (e.g. gs_* on
   monthly rows). Today these become bogus **0**s in the final files because
   `sum(z * weight, na.rm = TRUE)` of all-NA is 0. Reported as a behaviour change.

## Week convention (applies everywhere)

- `year` = **ISO year** on weekly rows (`lubridate::isoyear`), `week` = ISO week 1–53
  (`isoweek`), `week_start` = Monday date (`floor_date(date, "week", week_start = 1)`) — identical to
  the user's `iso_week_to_date(week, year)`; verified on 2019-12-30 / 2020-12-31 / 2021-01-03 /
  2025-12-29. `week`/`week_start` are NA on non-weekly rows, `month`/`quarter` NA on weekly rows.
- **Incomplete weeks are dropped** (fewer than 7 days of data — only happens at the edges of the
  data period, e.g. 2020-W01 starts 2019-12-30). Counts (wet days, bin days, DD) would otherwise be
  biased down. *Assumption — user can override.*
- **Week 53 normals** average only over the reference years that have a week 53 (≈1 in 5–6 years;
  only 2020 in the 2020–2025 test). Documented in code, not altered.
- One shared helper in `00_Functions.R`: `add_iso_week_cols_dt(df)` adds `iso_year`, `week`,
  `week_start`, and a `complete_week` flag (7 days present per x, y, iso_year, week). Reused by every
  stage — no local redefinition.

## Changes

### `script/00_Functions.R`
1. **New** `add_iso_week_cols_dt()` (above).
2. `compute_temperature_normals_dt()`: add a `weekly` block next to monthly/quarterly (min/max/mean/sd
   by x, y, week over complete weeks) and `bin_counts("week", "weekly")` grouping by **iso_year**
   instead of year for that call; include in the `rbindlist`/merge (merge key gains `week`).
3. `compute_precipitation_normals_dt()`: weekly quantiles + `by_year_week` → `weekly` averages,
   merged like monthly; added to `combined`.
4. `spatial_agg_era5()`:
   - add `week`, `week_start` to `grouping_vars`;
   - process **one frequency at a time** inside each file (split `df` by `freq` before the chunked
     join) so adding weekly rows doesn't multiply peak memory on the server;
   - save 4 files per level (`yearly/quarterly/monthly/weekly`) as **`.parquet`** via
     `arrow::write_parquet()`;
   - name files from the **source filename** (`weather_temperature_*` → `era5_temperature_...`,
     `weather_precipitation_*` → `era5_precipitation_...`) instead of `get_first()` — this also fixes
     the `era5_NA_daily_mean_...` misnaming flagged on 2026-09-14, since this exact code is being
     rewritten anyway.
   - Weighted sum unchanged.

### `script/02_WeatherNormals.R`
- Degree-day normals block: add `dd_normals_weekly` (bins summed by x, y, iso_year, week over
  complete weeks, averaged by x, y, week), `freq = "weekly"`, bound with the others.
- Dates stay 2020–2025 (user's own edit).

### `script/03_Time_Aggreg.R`
- Add ISO-week columns to `temperature_df`, `precipitation_df`, `degree_day_exposure`.
- Temperature: `weekly` stats (incl. cold/hot days), `bin_counts` weekly, weekly DD, weekly late-frost
  counts (events mapped to the ISO week of their frost day, zero-filled like monthly), join weekly
  temperature normals on (x, y, week, freq, statistic); bind into `temperature_df`.
- Precipitation: `dry/wet_spell_in_week`, `weekly` stats (incl. R90p…, Max_CDD/CWD), join weekly
  precipitation normals; bind into `precipitation_df`.
- Set `start_date`/`end_date` = 2020-01-01/2025-12-31 and normals reference "2020"/"2025" (working
  values for local tests; user sets 1970–2025 on the server).

### `script/04_Spat_Aggreg.R`
- Years → 2020/2025 for the local test; `pacman::p_load(arrow)`.

### `script/05_Join_Prepared_Data.R` — rewritten
The current script is legacy and destructive (overwrites every `.rds` in `data/prepared/`, keeps
only the last file in its join loop, writes to a relative path). New version:
- Standard `dir` header (ERA5_PROJECT_ROOT / here), sources `00_Functions.R`.
- For each level × frequency: read `era5_temperature_…parquet` and `era5_precipitation_…parquet`
  from `data/final/`; pivot temperature wide by statistic (`tmin_*`, `tmax_*`, `tmean_*`);
  statistic-invariant columns (DD, days-above, late-frost, GSL, gs_*_dd) kept once; join
  precipitation on (unit_id, unit_label, year, month, quarter, week, week_start, freq); assert no
  duplicate column names and one row per unit × period.
- Write `data/final/wide/era5_<level>_<freq>_<period>_reference_<ref>.parquet` (all 4 frequencies;
  weekly is the one the user asked for, the others come for free from the same code —
  *assumption*).

### Docs
- `.claude/references/era5-pipeline-knowledge-base.md` function registry + CLAUDE.md data-contract
  row for `data/final/` (Parquet, weekly, `wide/`). Minimal edits.

## Not in scope (flagged, not fixed)
- **Pre-existing:** in `03_Time_Aggreg.R:253–256`, the precipitation percentile thresholds
  (PREC0.90P…) used for R90p/R95p/R99p come from `slice(1)` of the normals per cell, which is the
  **January monthly** row (sort order), not the yearly/historical one. Adding weekly does not change
  which row is picked. User to decide separately.
- Stage 06, the Quarto notebook, the 1970–2025 server run.

## Verification (2020–2025 local)
0. **Baseline first:** before any code change, run the current 03 → 04 on 2020–2025 and back up
   the outputs (short scratch path, per the 2026-09-14 MAX_PATH lesson) for the differential check.
1. `arrow` installed (via `pacman::p_load`) — **needs installing on the server too**.
2. Run 02 → check `freq == "weekly"` rows exist in temperature, precipitation, DD normals; weeks
   1–53; week 53 present only from 2020.
3. Run 03 → for a sample cell: weekly `mean` equals the manual mean of its 7 daily values; weekly
   `wet_days + dry_days == 7`; weekly `days_bin_*` sum to 7 per statistic; `week_start` equals
   `iso_week_to_date(week, year)` (user's function) on all rows; no incomplete weeks.
4. Run 04 (all 4 levels) → 16 `.parquet` files per variable set in `data/final/`, correctly named
   (no `NA`); differential check: the **monthly/quarterly/yearly** outputs equal the pre-change
   outputs for the same inputs (max abs diff 0), i.e. adding weekly + per-freq processing changed
   nothing else. Unit counts match the 2026-09-14 log (communes 34,955, codes postaux 5,876, PRA 712,
   RA 540).
5. Run 05 → one row per unit × week, no duplicate columns, joins with a mock price table on
   (unit, week_start).
6. File sizes `.parquet` vs `.rds` reported; `quality_score.py` ≥ 80 on touched scripts;
   `./scripts/backtest.sh`.
7. Session log in `quality_reports/session_logs/2026-11-03_weekly-aggregation.md`. No commit unless
   asked.
