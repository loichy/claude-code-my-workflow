# Session Log — 2026-09-04 — Migrate download stage to ERA5-Land

## Goal

Move `01_Download.R` from plain ERA5 (25 km, `derived-era5-single-levels-daily-statistics`) to
ERA5-Land (~9 km) for daily minimum/maximum temperature, and add a real download path for total
precipitation (previously defined in `params` but filtered out before ever running). Drop daily
mean temperature — a future task will derive degree-days via sinusoidal interpolation between
tmin/tmax instead.

## Plan

`quality_reports/plans/ancient-fluttering-cray.md` (approved). Key points carried from planning:

- `derived-era5-land-daily-statistics` excludes accumulated variables (confirmed via ECMWF
  Confluence docs) — precipitation must come from the raw hourly `reanalysis-era5-land` dataset
  instead, requesting `time="00:00"` on day `D+1` to get day `D`'s full 24h total (ERA5-Land's
  own documented accumulation-reset convention), then re-labelling dates back by −1 day and
  re-bucketing into the correct month.
- Before writing any download code: a scratchpad live-API schema test (Step 0), **then** a
  ground-truth check of the downloaded precipitation against 4–5 Météo-France station
  observations (Step 0b, user-requested) — a day-shift or unit bug would otherwise pass a
  schema-only check silently.
- This session downloads only **2023** (one full year, all 3 variables) locally, not the full
  1960–2025 backfill — that is deferred to a remote server run once 02–05 are reworked to not
  need `daily_mean` (separate, not-yet-scheduled task).
- `02_WeatherNormals.R` / `03_Time_Aggreg.R` will not run correctly once `daily_mean` stops being
  downloaded — **left broken on purpose**, per explicit user decision, until that rework happens.

## Decisions confirmed with user (2026-09-04)

- Leave `02_WeatherNormals.R` / `03_Time_Aggreg.R` broken on `daily_mean` removal for now;
  rework approach (tmin/tmax directly vs. `(tmin+tmax)/2` proxy vs. sinusoidal interpolation)
  undecided, revisit later.
- Run a live CDS schema test before writing the real download code.
- Add a ground-truth comparison against Météo-France daily station data (RR) at 4–5 spread-out
  stations, on the same day(s) as the schema test, before trusting the precipitation shift/unit
  logic.
- Download only 2023 locally this session; full 1960–2025 backfill deferred to remote server.
- Previously-exposed API keys: **resolved** — user cleaned git history manually; no longer an
  open item.

## Step 0 — live CDS schema test (scratchpad, 2026-09-04)

Both datasets confirmed working with the request shape already assumed in the plan — **no
surprises on the schema side**:

- `derived-era5-land-daily-statistics` accepts `product_type = "reanalysis"`,
  `daily_statistic = "daily_minimum"`, `format = "netcdf"` — identical keys to the existing
  ERA5 (non-land) function, only the dataset name changes. Grid confirmed 0.1°×0.1°
  (~9-11 km), variable `t2m`, unit K.
- `reanalysis-era5-land` accepts `data_format = "netcdf"`, `time = "00:00"`. **New finding**:
  CDS returns this as a **`.zip`** (containing `data_0.nc`), not a bare `.nc`, even though
  `data_format = "netcdf"` was requested — the real download function must unzip it.
- `total_precipitation` units confirmed **meters** (`ncatt` "units" = "m") by reading the file's
  own metadata — the earlier web-search guess of "m/s" (in the plan's research notes) was wrong.
  Conversion is `× 1000` for mm, not `× 3.6e6`.
- Requesting `time="00:00"` on date `D+1` returns `valid_time` = `D+1 00:00` exactly as
  expected — the date arithmetic in the request behaves as documented.

## Step 0b — Météo-France ground-truth check (scratchpad, 2026-09-04)

5 stations tested (test dates 2023-06-01/02/03): Paris-Montsouris (75114001),
Lyon-Bron (69029001), Brest-Guipavas (29075001), Marignane (13054001),
Strasbourg-Entzheim (67124001). Station data: Météo-France "données climatologiques de base -
quotidiennes" via the data.gouv.fr API (dataset id `6569b51ae64326786e4e8e1a`), resource titles
of the form `QUOT_departement_<dept>_periode_1950-2024_RR-T-Vent` (discovered via the API, not
guessed).

**Caught and fixed a real bug during this check**: the script's "skip download if file exists"
cache did not check file size, so a prior download that had timed out mid-transfer left a
truncated `.csv.gz` that got silently reused. Fixed by comparing the cached file's size against
the API's declared `filesize` before trusting it. A full fresh re-download of the flagged file
(dept 69) reproduced byte-identical results, confirming this particular truncation happened to
not corrupt the specific rows read — but the fix stays, since that was luck, not a guarantee.

**Results (station RR vs. nearest ERA5-Land cell, mm/day):**

| Station | 06-01 | 06-02 | 06-03 | Verdict |
|---|---|---|---|---|
| Paris-Montsouris | 0 vs 0.0009 | 0 vs 0.0017 | 0 vs 0.0009 | dry/dry match |
| Strasbourg-Entzheim | 0 vs 0.0009 | 0 vs 0.0017 | 0 vs 0.0009 | dry/dry match |
| Brest-Guipavas | 0 vs 0.0047 | 0 vs 0.0017 | 0 vs 0.0156 | dry/dry match |
| Marignane | 0.4 vs NA | 0 vs NA | 0 vs NA | **NA** — coastal cell, see below |
| Lyon-Bron | 0 vs 0.038 | 7.1 vs 0.354 | 25.4 vs 3.83 | **large gap on wet days** (6-20×) |

Paris and Strasbourg's ERA5-Land values are bit-identical (0.0008583069, 0.001697,
0.0008523463 mm) — verified this is **not a coordinate/extraction bug**: `cellFromXY` maps them
to different grid cells (5236 vs 5772), but ~14.6% of all 17,871 France grid cells share this
exact tiny value, consistent with ERA5-Land's known near-zero numerical noise floor on genuinely
dry days, not a data pipeline defect.

Marignane's `NA`: confirmed the nearest grid cell (13959) is `NA` in the raster — Marignane
sits by the Étang de Berre / Mediterranean coast, and ERA5-Land masks non-land cells. **Flag for
later**: coastal French communes may hit `NA` ERA5-Land precipitation cells; the existing IDW
(communes) / area-weighted (PRA/RA) spatial aggregation in `spatial_agg_era5()` will need to
handle this (may already, at the coarser 25 km grid, encounter fewer such cases — untested).

**User decision (2026-09-04): proceed to Step 1 as planned** — the Lyon gap is treated as an
accepted, documented ERA5-Land limitation, not a blocker.

Lyon-Bron's gap: ERA5-Land underestimates the two wet days by a factor of ~6-20×
(0.354 vs 7.1 mm; 3.83 vs 25.4 mm). Direction (wet vs dry) and day are correct — no evidence of
a day-shift-backwards or unit-scale bug — but the magnitude gap is real and large. Corroborated
by literature (ERA5/ERA5-Land is documented to underestimate convective/heavy precipitation via
its sub-grid convection parameterization — e.g. Nature Sci. Rep. 2022 evaluation of ERA5-Land
over China). **This is a known reanalysis limitation, not a pipeline bug** — flagged to the user
before proceeding to Step 1, since it's their call whether this level of agreement is acceptable
for the intended use.

## Step 1/2 — implementation (2026-09-04)

- `script/00_Functions.R`: `download_era5_ecmwfr()` default `dataset` changed to
  `derived-era5-land-daily-statistics` (`product_type` kept as-is, not made NULL-able as the
  plan hedged — Step 0 confirmed it's accepted, so the contingency never materialized and
  adding unused optionality would be needless complexity). New functions
  `write_era5_daily_stat_nc()` (writes a `valid_time` = "days since 1970-01-01" dimension,
  matching the exact convention `extract_dates()` already expects — verified 2026-09-04 by
  round-tripping a real file through `write → extract_dates() → terra::rast()` before writing
  the real download function around it) and `download_era5_land_precip_daily()` (raw hourly
  request, +1 day shift, zip unwrapping, shift-back, month re-bucketing, `×1000` unit
  conversion, writes via the helper above).
- `script/01_Download.R`: `params` tribble now only `daily_minimum`/`daily_maximum`; the
  `filter()` that used to select those out of a longer list is gone (nothing left to filter);
  added the precip call. `start_date`/`end_date` **temporarily** `2023-01-01`/`2023-12-31`
  (`# TEMP:` comment in the file points back to this plan) — restore to
  `1960-01-01`/`2025-12-31` before the deferred remote-server backfill.
- Both files syntax-check clean (`Rscript -e "parse(file=...)"`).

## Runbook — the real 2023 download (this session)

Launched via `nohup Rscript script/01_Download.R > <log> 2>&1 &` from the repo root (Windows
process, not tied to this session's tool timeouts). Expect roughly 1-3 hours: 24 temperature
requests (2 statistics × 12 months) + ~13 precipitation requests (12 months, +1 extra whenever
a month's last day's request crosses into the next month), each with CDS queue/compute time
plus a fixed 45s pause between successful requests.

- **Progress:** `data/source/2m_temperature/{daily_minimum,daily_maximum}/*.nc` and
  `data/source/total_precipitation/daily_sum/*.nc` — one file per month per variable, 12 each
  expected at completion (36 files total).
- **If interrupted:** re-run `Rscript script/01_Download.R` — `wf_request()` re-issues any
  month not yet downloaded; already-downloaded months are not re-fetched by `ecmwfr` unless
  their target file is missing (check for partial/zero-byte files before assuming a month is
  done).
- **Verify success:** `terra::rast()` opens each file; `2m_temperature` files should have 28-31
  layers named by date; precipitation files likewise, with values in a plausible mm/day range
  (see Step 0b table above for reference magnitudes).

## STOPPED HERE (2026-09-04) — user shutting down machine, resume from this point

Deliberately killed the background download (PID 36720) rather than let a hard shutdown do it
mid-transfer, once confirmed nothing was left mid-write. Progress at stop:

- **1 file completed and verified**: `data/source/2m_temperature/daily_minimum/era5_2m_temperature_2023-01_daily_minimum.nc`
  (31 layers, 2023-01-01 to 2023-01-31, opens cleanly in `terra::rast()`) — this is also the
  first real confirmation that `download_era5_ecmwfr()` works end-to-end against
  `derived-era5-land-daily-statistics`, not just the Step 0 schema test.
- **Nothing else downloaded yet**: `daily_maximum` and `total_precipitation` directories are
  still empty. The run had not reached them.
- **All code and plan changes are saved to disk already** (this is not at risk from the
  shutdown): `script/00_Functions.R`, `script/01_Download.R`,
  `quality_reports/plans/ancient-fluttering-cray.md`, and this session log are all
  currently **untracked-but-on-disk** (`git status` confirms — not yet committed, nobody asked
  for a commit this session, so none was made).

**To resume next session:**
1. Read this file + `quality_reports/plans/ancient-fluttering-cray.md` first.
2. `Rscript script/01_Download.R` from the repo root — it will **re-request January's tmin**
   too (no "skip if file already exists" logic in `download_era5_ecmwfr()` or
   `download_era5_land_precip_daily()` — every month is always requested fresh). That's wasteful
   but not wrong; a possible future improvement (not done here, not asked for) would be to skip
   months whose output file already exists and passes a quick `terra::rast()` open-check.
3. Expect another ~1-3 hours for the remaining 23 temperature requests + ~13 precipitation
   requests (see "Runbook" above).
4. Nothing further needs re-deciding — Steps 0/0b are done and their findings are recorded
   above; this is purely re-running Step 1/2's already-approved code.
