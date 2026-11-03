# ERA5 Pipeline Knowledge Base

Institutional knowledge about this project's actual code, kept here so a session never has to
re-read all of `script/00_Functions.R` (1,500+ lines) from scratch to answer "what does this
function do" or "what does stage N expect from stage N-1." Update this file whenever a function
signature, directory convention, or pipeline dependency changes.

## Directory contract

Set once, at the top of every pipeline script, via `dir <- list(...)` in `00_Functions.R`:

| Variable | Path | Holds |
|---|---|---|
| `dir$source` | `data/source/` | Raw downloaded `.nc` files, one subfolder per `variable/statistic` |
| `dir$prepared` | `data/prepared/` | Intermediate `.rds`: per-file weather data.tables, climate normals, growing-season windows |
| `dir$sf` | `data/shapefiles/` | `communes.shp`, `codes_postaux.shp`, `pra.shp`, `ra.shp` — one explicitly-named shapefile per level, listed (with id/label columns + aggregation method) in the `spatial_units` config table at the top of `04_Spat_Aggreg.R` |
| `dir$final` | `data/final/` | Spatially aggregated outputs as Parquet datasets partitioned by year (`era5_<temperature\|precipitation>_<level>_<freq>_<period>_reference_<ref>/year=YYYY/part-0.parquet`; communes / codes postaux / PRA / RA × yearly / quarterly / monthly / weekly), plus `wide/` (stage 05). Read with `arrow::open_dataset()`. Since 2026-11-03 |
| `dir$output` | `output/` | Figures |
| `dir$script` | `here(dir$root, "script")` | Resolves to the top-level `script/` folder. `dir$root` itself is `Sys.getenv("ERA5_PROJECT_ROOT")` if that variable is set, else `here::here()` — see "Local/remote unification" below. |

All of `data/` and `output/` are gitignored (`.gitignore`: `data/*`, `prepared/*`) — never
expect these to be committed, and never propose committing raw or intermediate climate data.

**Not to be confused with `scripts/`** (plural) — the unrelated workflow-infrastructure folder
holding `backtest.sh`, `quality_score.py`, the checkers, etc. The two names are deliberately
similar; only `script/` (singular) holds the R pipeline.

## Function registry (`script/00_Functions.R`)

| Function | Purpose |
|---|---|
| `download_era5_ecmwfr(variable, start_date, end_date, statistic, area, key, output_dir, ...)` | Downloads ERA5 daily statistics from the CDS API via `ecmwfr::wf_request`, grouped by month, with retry/backoff on rate-limit or server errors and a fixed 45s pause between successful requests. |
| `extract_dates(nc_file)` | Reads the `valid_time` variable + its `units` attribute from a NetCDF file and returns the corresponding `Date` vector. |
| `process_era5_files(source_dir, variable, statistic, start_date, end_date)` | Finds matching `.nc` files in a date range, crops/masks them to France (via `rnaturalearth`), and returns one long-format data.frame per file (`x, y, date, <variable>_<statistic>`). |
| `add_iso_week_cols_dt(df, date_col)` | Adds ISO 8601 week keys (added 2026-11-03): `iso_year`, `week` (1–53), `week_start` (Monday, = `iso_week_to_date()` of the weekly price data), `complete_week` (all 7 days present; incomplete edge weeks are excluded from weekly aggregates). |
| `compute_temperature_normals_dt(df, value_col, rolling_window, percentiles, gs_windows)` | Per-cell monthly/quarterly/weekly (ISO)/historical temperature stats (min/max/mean/sd), rolling-window percentiles by day-of-year, day-count-in-temperature-bin tables, and (if `gs_windows` supplied) growing-season mean temperature under five season definitions. |
| `compute_precipitation_normals_dt(df, value_col, gs_windows)` | Per-cell monthly/quarterly/weekly (ISO)/yearly precipitation stats: wet/dry day counts, wet-day totals, 90th/95th/99th percentiles, and (if supplied) growing-season precipitation totals (five window definitions). |
| `build_spatial_weights_dt(rast_template, dir_sf, unit_cfg, overseas_drop)` | Builds spatial-aggregation weights for ONE spatial level (called once per level, not once per weather file): IDW (4 nearest neighbors, `method="idw"`) or area-weighted coverage-fraction via `exactextractr` (`method="area_weighted"`). Returns `data.table(unit_id, unit_label, x, y, weight)`, a common shape regardless of method. |
| `spatial_agg_era5(source_dir, start_year, end_year, start_reference_year, end_reference_year, spatial_level, spatial_units)` | The spatial-aggregation entry point, refactored (2026-09-14) to be config-table-driven: given one `spatial_level` (a row of the `spatial_units` tribble defined in `04_Spat_Aggreg.R` — communes/codes_postaux/pra/ra), builds weights via `build_spatial_weights_dt()` and writes one Parquet dataset per variable × frequency to `dir$final`, named with the spatial level and the variable taken from the source filename (2026-11-03: processes one frequency, then one year, at a time to bound memory; drops value columns that are entirely NA at a frequency instead of turning them into 0s; value columns stored as float32 via `as_float32_table()`, relative error ≤ 6e-8. Memory-bounded revision, same day: reads 03's per-year folders one year file at a time — a first pass over the years fixes the column set per frequency — and column-binds the variable chunks as they come instead of `Reduce(merge)`, with the group alignment asserted). `04_Spat_Aggreg.R` loops over all rows of `spatial_units` to cover every level. |
| `compute_gsl_dt(df, temp_col, temp_stat, warm_threshold, min_spell_days)` | ETCCDI growing-season-length index: first ≥6-day warm spell after Jan 1 to first ≥6-day cold spell after Jul 1 (DOY 183), per cell × year. |
| `compute_growing_season_windows(df, value_col, start_ref, end_ref, output_dir, ...)` | Builds and saves (`growing_season_windows_<start>_<end>.rds`) the per-cell × year DOY windows for five growing-season definitions: calendar Mar–Oct, Apr–Oct, Mar–Aug, Apr–Sep, and ETCCDI spell-based (via `compute_gsl_dt`). Consumed by both normals functions above. |
| `compute_late_frost_dt(df, tmin_col, temp_value, warm_threshold, warm_min_days, window_months)` | Detects late-frost events: a sub-zero day immediately following a ≥6-day warm spell, within a seasonal window (default Feb–May / here called with Mar–Jun). One row per event. |
| `compute_late_frost_intensity_dt(df, ...)` | Accumulated degree-days (mean temp above a threshold) between the first qualifying warm-spell start and the last spring frost day — a phenological heat-exposure-before-damage index. |
| `degree_days_from_bins_dt(df, bins, thresholds, by)` | Converts summed sub-daily bin-exposure hours (from `compute_degree_day_exposure_dt`) into degree-days above a threshold sweep (default 0:35°C): `sum((midpoint-T)*hours/24)` over bins above T. |
| `days_above_from_bins_dt(df, bins, thresholds, by)` | Companion to `degree_days_from_bins_dt()` (added 2026-09-14): same bin architecture, but a fraction-of-day count above each threshold (`sum(hours/24)` over bins above T) rather than a degree-day sum. |
| `join_spatial_outputs(dir_final, dir_out, spatial_level, freq_label, ...)` | Stage-05 join (added 2026-11-03): for one level × frequency, spreads temperature statistics wide (`tmin_*`, `tmax_*`, `tmean_*`), keeps statistic-invariant columns (DD, days-above, late frost, GSL, gs DD) once after checking they are identical, joins precipitation; one row per unit × period, written per year to `dir$final/wide/`. |

## Pipeline stage order and dependencies

| Stage | Script | Depends on | Produces |
|---|---|---|---|
| 1 | `01_Download.R` | CDS API key | `.nc` files in `dir$source/<variable>/<statistic>/` |
| 2 | `02_WeatherNormals.R` | Stage 1 output | Growing-season windows + climate normals `.rds` in `dir$prepared`. Daily files read once, then every normal computed per block of `cells_per_block` contiguous cells (default 500) and bound in (x, y) order — memory set by the block size, not the grid (2026-11-03) |
| 3 | `03_Time_Aggreg.R` | Stage 2 output (normals must already exist for the chosen reference period) | Yearly/quarterly/monthly weather series joined to normals, late-frost indices; weekly (ISO) series in separate tables. Runs one year at a time (reads Dec of yr-1 … Jan of yr+1 for ISO weeks crossing New Year) and writes one folder per table with one `.rds` per year: `dir$prepared/weather_<temperature\|precipitation>[_weekly]_<start>_<end>_reference_<ref>/<year>.rds` (2026-11-03) |
| 4 | `04_Spat_Aggreg.R` | Stage 3 output, shapefiles in `dir$sf` | Commune/codes-postaux/PRA/RA aggregates in `dir$final`. Reads the stage-3 folders whose name matches `weather_*_<start>_<end>_reference_<ref_start>_<ref_end>`, one year file at a time |
| 5 | `05_Join_Prepared_Data.R` | Stage 4 Parquet outputs | One table per level × frequency in `dir$final/wide/`: one row per unit × period, temperature + precipitation side by side (rewritten 2026-11-03; the previous version overwrote the `.rds` files in `dir$prepared`) |
| 6 | `06_Playing_with_Data.R` | Stage 3/5 output | Exploratory plots (not a pipeline stage — a scratch analysis script) |

## Directory reorganization (2026-09-03)

The R pipeline was moved from `scripts/R/` to a new top-level `script/` folder, so that
`dir$script <- here(dir$root, "script")` (already written that way in every stage) resolves
correctly. No R code changes were needed for this part — every local script already expected
this exact folder name. Verified by resolving `here(dir$root, "script", "00_Functions.R")` and
confirming `file.exists()` returns `TRUE`. The workflow-infra `scripts/` folder (plural) was
deliberately **not** renamed — see "Not to be confused with `scripts/`" above.

## Local/remote unification (2026-09-03) — stages 00–04

Stages 00–04 previously existed in two versions: local (Windows PC, `here::here()` throughout)
and `_remote` (Mac server, hardcoded absolute path `dir$root <- "/Users/lhenry/Data/ERA5_WeatherData/"`
+ `paste0()`). These have been merged into one script per stage; the `_remote.R` files are
deleted.

**Mechanism:** `dir$root` now resolves via `Sys.getenv("ERA5_PROJECT_ROOT")` if that variable is
set, otherwise via `here::here()`. Verified empirically (not assumed) that `here(dir$root, ...)`
respects an explicitly overridden `dir$root` rather than silently using its own auto-detected
root — see the scratch tests referenced in
`quality_reports/plans/2026-09-03_unify-local-remote-scripts.md`. No hardcoded absolute path
remains in any committed script (INV-10 compliant).

**What the remote Mac machine needs** (not done by this session — no access to that machine):
add one line to that machine's `~/.Renviron` (already gitignored, never committed):
`ERA5_PROJECT_ROOT=/Users/lhenry/Data/ERA5_WeatherData` — or confirm that directory already has
a `.Rproj`, `.git`, or `.here` marker file that `here::here()` can auto-detect instead. Given the
remote directory name (`ERA5_WeatherData`, no `_Claude` suffix) suggests it predates this fork,
the `~/.Renviron` route is the more reliable of the two.

**Two substantive parameter differences were resolved with the user, not guessed:**
- `02_WeatherNormals.R` reference period: **1971-01-01 to 2000-12-31** (matches the reference
  years already hardcoded in `04_Spat_Aggreg.R` and the `start_date_normals`/`end_date_normals`
  lookup tags in `03_Time_Aggreg.R` — all three now agree). The local version's prior
  2021–2024 was a leftover fast-iteration test edit, per the user.
- `01_Download.R` date range: **1960-01-01 to 2025-12-31** (the user's explicit choice,
  superseding both the prior local default of 1966–2019 and the remote's narrow Feb-1999 test
  window). All 4 variable/statistic rows are active.

**Not touched, left exactly as in both prior versions:** `01_Download.R`'s
`filter(statistic %in% c("daily_minimum","daily_maximum"))` before the `pwalk()` call still
restricts the actual download to those two statistics regardless of the full `params` table —
this line was identical in both the local and remote variants (not a local/remote divergence),
so unifying the two scripts did not touch it. If the intent is for a single run to fetch all 4
combinations, this filter needs a deliberate, separate decision.

## API key handling (fixed 2026-09-03)

`script/01_Download.R` and `Copernicus_ERA5.qmd` previously had two live CDS/ECMWF API keys
hardcoded in plaintext — the user's own, and a colleague's ("Inès"), the latter appearing only
in a comment and two demo code chunks in the `.qmd`. Both are now read via
`Sys.getenv("CDS_API_KEY")`, sourced from a local `.Renviron` (already gitignored, never
committed); `01_Download.R` fails fast with a clear message if the variable is unset. The
colleague's key was removed entirely rather than genericized — a shared repo should never carry
another person's credential, even in a comment. `.Renviron.example` (committable, no real
values) documents both `CDS_API_KEY` and `ERA5_PROJECT_ROOT` for anyone setting up a fresh
checkout.

**Correction to an earlier session's note:** a prior version of this file said the exposed key
was "in git history regardless of any future edit." That claim was not actually checked at the
time. It has since been verified false: `git log --all -- script/01_Download.R
scripts/R/01_Download.R Copernicus_ERA5.qmd` returns no commits — these files (and the keys in
them) were untracked in this repo the entire time, so rotation is not forced by git history
here. Whether to rotate anyway (e.g. because the key was shared elsewhere, such as email or
another repo) is the user's call, not something this repo's history can settle either way.

## Known Issues (flagged 2026-09-03, not fixed)

| Issue | Where | Detail |
|---|---|---|
| `01_Download.R` statistic filter | `script/01_Download.R` | See "Not touched" note above — the download call only ever requests `daily_minimum`/`daily_maximum` regardless of the full `params` table. |

## Fixes decided with the user (2026-11-03)

- **Precipitation thresholds in mm.** Precipitation is converted m → mm at download
  (`process`/download step, `* 1000`), so wet/very-wet thresholds are 1 / 10 / 20 mm (were
  0.001 / 0.010 / 0.020, i.e. ≥0.001 mm counted as wet) in `compute_precipitation_normals_dt()`
  and `03_Time_Aggreg.R`.
- **R90p/R95p/R99p thresholds** come from the **yearly** precipitation-normals row of each cell
  (`filter(freq == "yearly")`, uniqueness asserted), not `slice(1)` (= January monthly row).
- **Bin-count normals** average over all reference years, absent years counted as 0
  (`sum / n_years`), not only over years where the bin occurred.
- **Leap years in percentiles.** Day-of-year targets labelled from a fixed non-leap calendar
  (365 targets, 31 Dec always present); 29 Feb observations enter the windows containing 28 Feb.
  03 adds the 29 Feb target as the mean of 28 Feb and 1 Mar.
- **float32 storage** of value columns in `dir$final` (`as_float32_table()`), accepted after the
  measured loss (relative ≤ 6e-8; ≤ 1.9e-6 °C, 1.5e-5 mm).

## Cross-references

- `CLAUDE.md` — points here for pipeline/function detail instead of inlining it.
- `.claude/rules/r-code-conventions.md` — general R standards (this file is domain knowledge, not conventions).
- `.claude/rules/content-invariants.md` — INV-9–INV-12 (R script invariants) apply to this codebase; INV-1–INV-8 (slide invariants) are dormant here.
