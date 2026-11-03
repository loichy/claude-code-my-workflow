# Plan: Sine-interpolated degree-day exposure bins (Ortiz-Bobea method)

**Status:** COMPLETED (2026-09-09) — see `quality_reports/session_logs/2026-09-09_degree-day-exposure-bins.md` for the implementation record, including a real bug found and fixed during verification (a missing `doy` column in `03_Time_Aggreg.R`'s section 4b).
**Date:** 2026-09-08

## Context

`01_Download.R` was migrated to ERA5-Land in the previous session and now downloads only
`daily_minimum`/`daily_maximum` temperature and `total_precipitation` — `daily_mean` is gone,
deliberately, with a future task to derive degree-days via sinusoidal tmin/tmax interpolation
instead (recorded in `quality_reports/session_logs/2026-09-04_era5-land-migration.md`). That
future task is this one. `02_WeatherNormals.R` and `03_Time_Aggreg.R` are currently broken
wherever they reference `daily_mean` (an ERA5 file that no longer exists), and `03`'s existing
degree-day computation (`compute_dd`/`gsdd_yearly`) is a crude single-daily-value
`sum(pmax(temp_C - T, 0))`, which cannot use tmin/tmax exposure information anyway.

The user wants to replace this with the exposure/degree-day-bin method from
`ortiz-bobea-handbook/` (Handbook of Agricultural Economics, Ch. 76, §4.2–4.3, Figs. 6–7,
`functions.R`'s `fun$sine.approx` + `fun$exposuretobins`): interpolate a sine curve between
each day's Tmin/Tmax (and the next day's Tmin), then bin the sub-daily trajectory into 1°C
exposure bins (hours per bin), from which degree-days at any threshold are a simple weighted
sum. The user wants the *procedure* followed exactly, adapted to this pipeline's own
data.table/long-format conventions rather than Ortiz-Bobea's raster-stack/matrix machinery.

**Confirmed design decisions (asked via AskUserQuestion, 2026-09-08):**
- Interpolation resolution: **15-minute** (matches Ortiz-Bobea exactly, `trez = 15/60`).
- Bin range: **-15°C to 45°C** (France-appropriate, narrower than Ortiz-Bobea's US-wide -10/50).
- The new bin-exposure degree-days **replace** `03_Time_Aggreg.R`'s existing
  `dd_above*`/`gsdd_above*` logic entirely (that logic is broken anyway without `daily_mean`).
- GSL (`compute_gsl_dt`) and late-frost-intensity (`compute_late_frost_intensity_dt`), which also
  depend on a `daily_mean`-like series, are addressed **now**, in this same plan, using the mean
  of the sine-interpolated sub-daily points as the `daily_mean` substitute — mathematically this
  converges to `(tmin+tmax)/2` (verified analytically below), so it is not a new assumption, just
  the existing "proxy" option from the Sept 4 session log's undecided list, arrived at as a
  byproduct of building the exposure-bin function anyway. `compute_late_frost_dt` itself is
  **unaffected** — it already uses tmin only (deliberately, per its own doc comment), never mean.

## The math (verified analytically, matches Ortiz-Bobea `fun$sine.approx`)

For cell-day *d*: rising half (midnight→noon) is `mean1 + amp1*sin(Bt - C)` with
`mean1=(tmax_d+tmin_d)/2`, `amp1=(tmax_d-tmin_d)/2`; falling half (noon→midnight) is
`mean2 + amp2*sin(Bt - C)` with `mean2=(tmax_d+tmin_{d+1})/2`, `amp2=(tmax_d-tmin_{d+1})/2`
(`B=2π/24`, `C=π/2`). The average of `sin(Bt-C)` over each half-day is exactly 0 (integral of
`sin` over a half period), so the continuous-time mean of the interpolated day equals the
average of `mean1` and `mean2` — i.e. essentially `(tmin+tmax)/2`, confirming the derived mean is
a legitimate `daily_mean` substitute, not a new approximation layered on top of the exposure-bin
method.

Degree-days above threshold *T* over any period = `Σ_{bins k: mid_k > T} (mid_k - T) × hours_k/24`
— the same piecewise-linear approximation the existing crude code used, just computed against the
sub-daily bin histogram instead of a single daily value, which is the entire point of the method
(captures diurnal swings a daily mean/min/max cannot).

## New functions in `script/00_Functions.R`

Following the file's existing `_dt` naming/style (data.table `[...]`, banner-comment header,
commented example-assignment stub, "Returns:" column list documented in the header):

1. **`compute_degree_day_exposure_dt(df, tmin_col, tmax_col, date_col = "date", trez = 15/60, bins = -15:45)`**
   - Input: a data.table with one row per `(x, y, date)`, Celsius `tmin_col`/`tmax_col` columns
     (i.e. called *after* the existing `- 273.15` conversion already done in `02`/`03`, exactly
     like every other `_dt` function in the file).
   - `setorder(df, x, y, date)`; `df[, tmin_next := shift(tmin_C, -1), by = .(x, y)]`; the final
     date in the whole series has no next row — `fifelse(is.na(tmin_next), tmin_C, tmin_next)`,
     mirroring Ortiz-Bobea's own end-of-series duplicate-last-day fallback (`1_weather_data.R`
     line ~528).
   - Builds the 96-point (15-min × 2 halves × 48) sub-daily trajectory **vectorized across all
     rows at once** via the same matrix-outer-product technique as `fun$sine.approx` (shared
     phase-angle vector, `mean1/amp1` for the rising half, `mean2/amp2` for the falling half) —
     adapted from a per-raster-cell-row matrix to a per-`(x,y,date)`-row matrix, since our rows
     are already long-format daily observations rather than raster cells within one month block.
   - Bins each row's 96 sub-daily points via `findInterval` + `tabulate` scaled by `trez`
     (`fun$exposuretobins`'s exact mechanism), with a wide base grid (e.g. `seq(-60.5, 60.5, 1)`)
     folded into the `-15`/`45` edge bins so nothing outside the -15/45 range is lost, just like
     Ortiz-Bobea's left/right aggregation.
   - Returns one row per `(x, y, date)`: `x, y, date, mean_C_sine, bin_m15_m14, bin_m14_m13, ...,
     bin_44_45` (hours, summing to 24 per row).
   - Chunk internally (e.g. 500-row blocks, like Ortiz-Bobea's own `index <- ceiling((1:nrow(m))/500)`)
     to bound peak matrix memory on the full multi-decade table.

2. **`degree_days_from_bins_dt(df, bin_cols, thresholds = 0:35, by)`**
   - Given any data.table already carrying summed bin-hours over the desired period (a month, a
     quarter, a year, a growing-season window — summing hours *before* calling this, since the
     `Σ(mid_k - T)×hours_k/24` formula is linear in hours and commutes with summation), applies
     the threshold formula for every `T` in `thresholds`, producing `dd_above00 ... dd_above35`
     grouped `by`. This is the one reusable piece that both `02` (averaged across reference
     years) and `03` (per actual year) call identically — replacing the ad hoc inline
     `compute_dd()`/`compute_one()` closures currently duplicated in `03_Time_Aggreg.R`.

3. **Signature addition, not a new function — `compute_growing_season_windows()` and
   `compute_gsl_dt()` gain `already_celsius = FALSE`** (default preserves current behavior for
   any other caller). `02_WeatherNormals.R` will pass `mean_C_sine` with `already_celsius = TRUE`
   so the function skips its internal `- 273.15` (the derived mean is already Celsius; forcing a
   round-trip through a fake Kelvin value would be needless complexity). `03_Time_Aggreg.R` does
   not need this change — it builds `temp_C`/`statistic` columns itself before calling the
   `_dt` functions, so appending a `statistic == "daily_mean"` block built from `mean_C_sine`
   slots in with zero signature changes there.

## `script/02_WeatherNormals.R` changes

- Drop `daily_mean` from `params` (no longer downloaded).
- Build the tmin/tmax wide table (as `03` already does for its own temperature merge), call
  `compute_degree_day_exposure_dt()` once over the 1971–2000 reference period.
- Feed `mean_C_sine` (as a synthetic `statistic == "daily_mean"` row set, `already_celsius = TRUE`)
  into `compute_growing_season_windows()` in place of the current real `daily_mean` — this is the
  one part of `02` that currently *requires* `daily_mean` and would otherwise stay broken.
- New: **climatic normals of degree-day exposure** — sum bin-hours to monthly/quarterly/historical
  (mirroring the existing `freq` convention in `compute_temperature_normals_dt`) and separately to
  each of the three growing-season windows (`gs_mar_oct`, `gs_apr_oct`, `gs_etccdi`, using the
  already-saved `gs_windows` table exactly as `compute_temperature_normals_dt`'s `gs_temp_normals`
  block already does), average across reference years, then call `degree_days_from_bins_dt()`.
  Save as two new files paralleling the existing normals pair:
  - `climate_normales_degree_days_<start>_<end>.rds` (monthly/quarterly/historical, `dd_above00..35`)
  - `climate_normales_gs_degree_days_<start>_<end>.rds` (one row per x,y; `gs_mar_oct_dd_above00..35`,
    `gs_apr_oct_dd_above00..35`, `gs_etccdi_dd_above00..35`)

## `script/03_Time_Aggreg.R` changes

- Drop `daily_mean` from `params`.
- Build `mean_C_sine` + bin-exposure once over the full analysis period via the same new function;
  append `mean_C_sine` as a synthetic `statistic == "daily_mean"` block to `df` so `compute_gsl_dt()`
  (section 4c) and `compute_late_frost_intensity_dt()` (section 4e) work unmodified.
  `compute_late_frost_dt()` (section 4d) is untouched — tmin-only, never needed `daily_mean`.
- Replace section **4b** (`compute_dd`/`dd_monthly`/`dd_quarterly`/`dd_yearly`) with: sum bin-hours
  to month/quarter/year, then `degree_days_from_bins_dt()` — same output column names
  (`dd_above00..35`) so the rest of the script (the `left_join`s into `monthly`/`quarterly`/`yearly`)
  needs no further changes.
- Replace section **4c-bis** (single ETCCDI-window `gsdd_yearly`) with degree-days over **all
  three** growing-season definitions, not just ETCCDI (the user asked for "the various growing
  season definitions"): reuse the `gs_mar_oct_start_doy`/`gs_apr_oct_start_doy` windows already
  computed in section 4c-quater and the `gsl_yearly` ETCCDI window from 4c, filter the bin-hours
  table to each window per cell-year, sum, then `degree_days_from_bins_dt()`. Output columns:
  `gs_mar_oct_dd_above00..35`, `gs_apr_oct_dd_above00..35`, `gs_etccdi_dd_above00..35` (renaming
  the current `gsdd_above*` → `gs_etccdi_dd_above*` for naming consistency with the `gs_*_tmean`/
  `gs_*_precip_total` columns sections 4c-quater and 4-bis already produce).

## Verification

1. Unit-check the new functions directly against a handful of real cell-days from the local 2023
   data (`data/source/2m_temperature/daily_{minimum,maximum}/*2023*.nc`): confirm
   `mean_C_sine ≈ (tmin_C+tmax_C)/2` (small deviations only at month boundaries / the derived
   `tmin_next`), confirm each row's bin-hours sum to 24, and spot-check one cell's bin distribution
   against a plot resembling Fig. 6.
2. Run `02_WeatherNormals.R` and `03_Time_Aggreg.R` end-to-end. The reference/analysis date ranges
   in both scripts (1971-2000, 1980-2024) exceed what's downloaded locally (2023 only) — temporarily
   point both at 2023-01-01/2023-12-31 for this local verification (same pattern already used for
   `01_Download.R`'s `# TEMP:` comment), confirming the scripts complete without error and produce
   sane `.rds` outputs in `dir$prepared`. A full historical run stays deferred to the remote server
   per the existing backfill plan.
3. `Rscript -e "parse(file='script/00_Functions.R')"` / same for `02`/`03` before running, catching
   syntax errors cheaply first (per `agent-authored-code.md`'s bulk-edit discipline — read a sample
   of real output, don't trust a green exit code alone).
4. Report the memory/runtime profile of `compute_degree_day_exposure_dt()` on the 2023 test run so
   the eventual full 1960-2025 remote-server backfill has a real number to extrapolate from, rather
   than guessing.

## Files touched

- `script/00_Functions.R` — 2 new functions, 2-argument addition to 2 existing functions.
- `script/02_WeatherNormals.R` — drop `daily_mean` from `params`, wire `mean_C_sine` into
  `compute_growing_season_windows()`, add the degree-day-exposure normals block + 2 new saved files.
- `script/03_Time_Aggreg.R` — drop `daily_mean` from `params`, wire `mean_C_sine` in, replace
  sections 4b and 4c-bis.
