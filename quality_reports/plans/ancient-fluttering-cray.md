**Status:** DRAFT

**Supersedes:** `quality_reports/plans/2026-09-03_test-era5-land-schema` (informally named
`silly-sprouting-pudding.md`) — that draft's live-schema-test step is absorbed into this plan's
verification phase (Step 0 below) rather than run standalone.

# Context

The pipeline currently downloads plain ERA5 (`derived-era5-single-levels-daily-statistics`,
~25×25 km grid) for `2m_temperature` (daily_mean, daily_minimum, daily_maximum) and, nominally,
`total_precipitation` (daily_sum) — though a `filter(statistic %in% c("daily_minimum",
"daily_maximum"))` in `01_Download.R` means precipitation has never actually been downloaded in
practice (flagged as an open question in the 2026-09-03 unify-scripts session).

The user wants to move to **ERA5-Land** (~9×9 km grid — the actual native resolution; corrected
from "8×8km" in the request, informational only) for the finer spatial resolution, and to
narrow the downloaded variables to exactly: **daily minimum temperature, daily maximum
temperature, and total (daily) precipitation** — dropping daily mean temperature, because a
future task will derive degree-days via sinusoidal interpolation between tmin/tmax rather than
from a downloaded daily mean.

`data/source/`, `data/prepared/`, and `data/final/` currently hold **stale legacy outputs from
a prior full run of the old 25 km ERA5 pipeline** (`era5_2m_temperature_daily_mean_*`,
`era5_total_precipitation_daily_sum_*`, 1980–2024, reference 1971–2000) — `data/source/` itself
is empty (no raw `.nc` files currently present), so there is nothing to migrate or conflict
with. These stale `prepared`/`final` files are left untouched by this plan; they will need
regeneration once the new ERA5-Land download completes and stages 02–05 are updated to consume
it (separate, future work).

## Two datasets, two different request shapes (verified via ECMWF documentation, 2026-09-04)

1. **`derived-era5-land-daily-statistics`** — for tmin/tmax. Confirmed via the CDS dataset page
   and the ECMWF Confluence "ERA5 family post-processed daily statistics" doc: it supports
   `daily_mean` / `daily_maximum` / `daily_minimum`, but **explicitly excludes accumulated
   variables** ("the accumulated variables are omitted (e.g. total precipitation, runoff,
   etc.)"). So **precipitation cannot come from this dataset at all** — confirming assumption
   in the superseded draft plan.
2. **`reanalysis-era5-land`** (raw hourly) — for `total_precipitation`. Per the ECMWF Confluence
   "ERA5-Land: data documentation" page: accumulations reset **daily at 00 UTC** (not the
   twice-daily 06/18 UTC cycle used by full ERA5), and critically: *"For the CDS time of 00 UTC,
   the accumulation is over the 24 hours ending at 00 UTC, i.e. during the previous day."*
   **Consequence:** requesting `time = "00:00"` on calendar date `D+1` returns the complete
   24h accumulated total for calendar day `D`. Only one hourly timestep per day needs to be
   requested (not all 24), which is both correct per ECMWF's own convention and far cheaper than
   downloading a full day of hourly steps and summing.

**Still unverified against the live API** (exactly what the superseded draft plan wanted to
test): whether `derived-era5-land-daily-statistics` accepts/needs a `product_type` key, the
exact `daily_statistic` string spelling, and the actual `units` attribute on the downloaded
`total_precipitation` field (documentation is not fully explicit — must read the `.nc` file's
own metadata rather than assume a conversion factor). This is why a live test comes first
(agreed with the user).

## Decisions (confirmed with user)

- **daily_mean removal breaks `02_WeatherNormals.R` and `03_Time_Aggreg.R` today** — both key
  growing-season-window / ETCCDI-spell-detection / degree-day / late-frost logic off
  `statistic == "daily_mean"`. **Decision: leave them broken for now.** This download-stage
  change is deliberately scoped to download only. A **future session** will rework those two
  scripts to compute everything from tmin/tmax (either directly, or via a daily-mean proxy
  `(tmin+tmax)/2` as an interim step, or via the sinusoidal-interpolation degree-day method the
  user described) — **not decided yet, to be revisited later.** This note is the durable record
  of that decision for a future session picking this up.
- **Run a small live-API test before the full 1960–2025 backfill**, to lock down the two
  datasets' exact request schemas and the precipitation unit/shift logic against real CDS
  responses before queuing a 66-year download that could fail partway or silently mislabel data.

# Approach

## Step 0 — Live schema verification (scratchpad only, nothing committed)

One throwaway script in the session scratchpad (not the repo), using the already-configured
`CDS_API_KEY`:

1. Minimal `derived-era5-land-daily-statistics` request: 2–3 days, one variable
   (`2m_temperature`, `daily_minimum`), France bbox. Try once with `product_type =
   "reanalysis"` and, if that 400s, retry without the key. Confirms dataset name, `daily_statistic`
   spelling, and whether `product_type` is accepted.
2. Minimal `reanalysis-era5-land` request: `total_precipitation`, `time = "00:00"`, a 3-day date
   range shifted +1 day (i.e. request days D+1 for target days D), France bbox, `data_format =
   "netcdf"`. Open the result with `terra::rast()`, read the `units` attribute directly (do not
   assume m vs m/s), and sanity-check the shifted-back date labels against a day with known
   rainfall (or just confirm the value is a plausible daily total, not obviously a rate).
3. Report whatever CDS returns — a specific rejection is itself useful (informs the real
   request keys), a success confirms the plan below is implementable as designed.

No repository files touched by this step.

## Step 0b — Ground-truth check against Météo-France stations (user-requested)

Schema validation (Step 0) only proves the request doesn't error and the units look plausible.
It does **not** prove the precipitation values are *right* — a day-shift-by-one bug or a wrong
grid cell would still "succeed" silently. So before trusting the small download enough to design
around it, compare it against real station observations, on the same day(s) as the Step 0 test:

1. **Ground truth source:** Météo-France's public "Données climatologiques de base -
   quotidiennes" dataset on data.gouv.fr (no API key needed) —
   <https://www.data.gouv.fr/datasets/donnees-climatologiques-de-base-quotidiennes>. It is
   published as one compressed CSV per département, with columns including `NUM_POSTE`,
   `NOM_USUEL`, `LAT`, `LON`, and `RR` (daily precipitation total, mm, UTC day — the same
   calendar-day convention already established for ERA5-Land in Step 0). A companion small CSV
   on the same dataset page carries the station list (id / name / lat / lon / altitude /
   département) needed to pick stations and know which département file to fetch.
2. **Pick 4–5 long-running synoptic stations spread across distinct climates**, e.g.
   Paris-Montsouris, Lyon-Bron, Brest-Guipavas, Marseille-Marignane, Strasbourg-Entzheim (final
   choice made at execution time from the station-list CSV — any similarly-spread set is fine;
   the spread matters more than these exact five).
3. For each station: download its département's daily CSV, filter to `NUM_POSTE` + the Step 0
   test date(s), read `RR`. Find the ERA5-Land grid cell nearest the station's (LAT, LON) in the
   Step 0 `.nc` output, read its shifted-back daily total (already unit-converted per Step 0).
4. **Compare, do not expect an exact match** — a ~9 km grid-cell average vs. a point gauge will
   diverge, especially for convective rain — but the comparison should show: right order of
   magnitude, wet/dry agreement (a station reporting 0mm should not line up with a large ERA5-Land
   value and vice versa), and no gross scale error (e.g. a factor of 1000 from a units mistake, or
   values suspiciously identical to the *following* day's — a sign the day-shift logic is
   backwards). This is a **gross-error catch**, not a precision validation.
5. Record the 4–5 comparisons (station, date, station RR, nearest-cell ERA5-Land value, %
   difference) in the session log for this task — this is the evidence that the precipitation
   day-shift and units are correct before Step 1's function is written around them.

Still scratchpad-only; no repository files touched.

## Step 1 — `script/00_Functions.R`

- **`download_era5_ecmwfr()`**: change default `dataset` to
  `"derived-era5-land-daily-statistics"`. Make `product_type` accept `NULL` (omit the key from
  the request list entirely when `NULL`) so Step 0's finding can be applied without further
  redesign. No other change to this function — it continues to serve tmin/tmax exactly as it
  serves temperature today, just against the land dataset.
- **New function `download_era5_land_precip_daily()`** (raw-hourly precip → daily totals),
  parallel in spirit to `download_era5_ecmwfr()` but with the shape the raw hourly dataset
  actually needs:
  - Dataset `reanalysis-era5-land`, `variable = "total_precipitation"`, `time = "00:00"` only,
    `data_format = "netcdf"`, no `product_type`, same `area` bbox, same retry/backoff logic
    (reuse the existing retry loop shape from `download_era5_ecmwfr` rather than duplicating it
    ad hoc).
  - Requests calendar day `D+1` to obtain day `D`'s total (per the confirmed CDS convention
    above) — computed via simple date arithmetic (`+ days(1)`), not a special-cased "next
    month" hack; this naturally spans month/year boundaries the same way `seq(ymd(...), ...)`
    already does elsewhere in this file.
  - After download, re-labels each returned timestep's date back by **−1 day** (the requested
    date minus one) and **re-buckets output files by the true (shifted-back) year-month**, not
    the requested year-month — a day requested as e.g. `2024-02-01` to represent `2024-01-31`
    must land in the **January** output file, not February's.
  - Applies the unit conversion determined empirically in Step 0 (do not hardcode a guessed
    factor).
  - Writes output using the **same naming convention** the rest of the pipeline already expects:
    `era5_total_precipitation_<YYYY-MM>_daily_sum.nc`, so `process_era5_files()` and
    `extract_dates()` in this same file keep working **unmodified** for precipitation.

## Step 2 — `script/01_Download.R`

- `params` tribble: drop the `daily_mean` row; keep `daily_minimum` / `daily_maximum` for
  `2m_temperature`; drop the `total_precipitation` row from this tribble (it moves to its own
  call, since its request shape no longer fits the `pwalk(~download_era5_ecmwfr(...))` pattern).
- Remove the now-redundant `filter(statistic %in% c("daily_minimum", "daily_maximum"))` (both
  remaining rows already are min/max).
- Add one call to `download_era5_land_precip_daily()` for `total_precipitation`, same
  `start_date`/`end_date`/`output_dir`/`key`.
- No change to the manual land-sea-mask download section.
- **`start_date`/`end_date` temporarily set to `"2023-01-01"` / `"2023-12-31"`** (one full
  calendar year, all three variables), not the eventual `1960`–`2025` range — see "Scope of
  this run" below. Marked with an inline `# TEMP:` comment pointing at this plan file, so it is
  a visible, trackable state rather than a silently-wrong default.

## Scope of this run: one year, not the full 1960–2025 backfill

Per user decision: the full 66-year backfill takes over a day and will be run **later, on the
remote server**, once the whole pipeline (02–05) is confirmed working end-to-end. This session's
job is to get **one full calendar year (2023)** of all three variables (tmin, tmax,
total_precipitation) downloaded locally, so the next task — reworking `02_WeatherNormals.R` /
`03_Time_Aggreg.R` off `daily_mean` (deferred follow-up #1 above) — has real ERA5-Land data to
iterate against quickly. 2023 chosen as a safe default: a complete calendar year with no
near-real-time release latency (ERA5-Land typically lags 2–3 months); override if a different
year is preferred.

**Explicit follow-up, so this isn't silently forgotten:** before the eventual remote-server run,
`start_date`/`end_date` in `01_Download.R` must be restored to `"1960-01-01"` / `"2025-12-31"`.

## Deferred follow-ups (explicitly logged for a future session, per user instruction)

1. **Rework `02_WeatherNormals.R` / `03_Time_Aggreg.R` off `daily_mean`.** Growing-season-window
   detection (ETCCDI spell), degree-day bins (`dd_mean_aboveXX`), GSL, and late-frost intensity
   all currently require a `daily_mean` statistic that will no longer be downloaded. Approach
   undecided: derive from tmin/tmax directly, a `(tmin+tmax)/2` proxy, or the user's planned
   sinusoidal-interpolation method for degree days. **Not scheduled — revisit when this comes
   up again.**
2. Regenerate `data/prepared/` and `data/final/` once the new ERA5-Land download completes and
   02–05 are updated — the files currently there are from the old 25 km ERA5 run.
2b. **Full 1960–2025 backfill, deferred to the remote server.** This session downloads only
    2023 locally (see "Scope of this run" above). Before that remote run: restore
    `start_date`/`end_date` in `01_Download.R` to `"1960-01-01"` / `"2025-12-31"` (currently
    `# TEMP`-commented to 2023), and confirm `ERA5_PROJECT_ROOT` is set on that machine per the
    2026-09-03 unify-scripts session log.
3. **Time-boundary inconsistency to flag, not fix:** temperature daily min/max is requested with
   `time_zone = "utc+02:00"` (a local-day convention), while precipitation's day boundary (per
   Step 0/1 above) is a **UTC** calendar day. The two variables' "day" will be offset by up to 2
   hours. This predates this task and is not changed here — just surfaced so it's a conscious
   choice next time daily boundaries matter for a scientific claim.
4. Carried over from prior sessions (unchanged by this plan): whether to rotate the two
   previously-exposed API keys — **user confirmed this is resolved (git history cleaned
   manually)**, so this item is now closed, not carried forward further. Template meta-docs
   cleanup is still open and still unscheduled.

# Verification

1. Step 0's live test succeeds (or fails in a way that tells us the correct key/value directly),
   **and** Step 0b's 4–5-station ground-truth comparison shows plausible agreement (right order
   of magnitude, correct wet/dry pattern, no scale or day-shift error) — before touching any
   repository file for Step 1–2.
2. After Step 1–2, `Rscript -e "parse(file='script/00_Functions.R')"` and same for
   `01_Download.R` — syntax-check only (matches this repo's existing verification standard for
   download-stage changes, per the 2026-09-03 unify-scripts session).
3. Run `01_Download.R` for the **2023 test year** end-to-end (all three variables) and confirm:
   `.nc` files land under `data/source/2m_temperature/{daily_minimum,daily_maximum}/` and
   `data/source/total_precipitation/daily_sum/`, one file per month for the full year;
   `terra::rast()` opens all of them; the precipitation files' dates are correctly shifted back
   and bucketed into the right month; a spot-checked precipitation value is a plausible daily
   total (consistent with the Step 0b station comparison).
4. The full `1960-01-01`–`2025-12-31` backfill is **out of scope for this session** — deferred
   to the remote server per deferred follow-up #2b above.
5. `check-repo-hygiene.py` and `check-surface-sync.py` clean (standard for this repo).
6. Session log written at `quality_reports/session_logs/` recording the live-test outcome, the
   final confirmed request schema for both datasets, and the deferred-follow-ups list above —
   so a future session has this without re-deriving it.
