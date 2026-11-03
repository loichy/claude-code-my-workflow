**Status:** DRAFT (test-only plan — the full ERA5-Land migration plan follows after this)

# Context

Before designing the full ERA5-Land migration, two request-schema assumptions (drawn from CDS
documentation and web search, not verified against the live API) need a real test:

1. `derived-era5-land-daily-statistics` accepts the same request shape as the currently-used
   `derived-era5-single-levels-daily-statistics` (same `dataset_short_name`-style keys:
   `product_type`, `variable`, `year`/`month`/`day`, `daily_statistic`, `time_zone`, `area`,
   `format`).
2. `reanalysis-era5-land` (raw hourly) accepts `variable`/`year`/`month`/`day`/`time`/`area`/
   `data_format` (no `product_type`) — the modern CDS-Beta-style key set found in a working
   example, as opposed to the older `format` key the current codebase's daily-statistics
   requests use.

Getting either wrong would surface immediately as an HTTP/API error (fail-loud, not silent),
which is exactly why testing now — before writing any pipeline code — is worth the CDS queue
wait.

# Approach

Write one throwaway script to the session scratchpad (never committed, not part of the repo)
that:

- Reads `CDS_API_KEY` from the already-configured `.Renviron` (no key duplicated in the script).
- Sends a **minimal** request for each of the two datasets: a 2–3 day range in June 2023, the
  same France bounding box already used in `00_Functions.R` (`c(52, -6, 41, 10)`), one variable
  each (`2m_temperature` daily_minimum for the statistics dataset; `total_precipitation` at
  `time = "00:00"` for the hourly dataset — the pure-UTC-day convention just confirmed).
- Writes output to the scratchpad only, never to `data/source/`.
- Catches and reports any API error clearly rather than letting the script die uninformatively.

No repository files are touched by this step. If a request is rejected, the error message
itself will show what the correct key/value actually is (CDS validation errors are typically
specific), which will directly inform the real implementation plan that follows.

# Verification

- The test succeeds if both `.nc` files download and `terra::rast()` can open them, confirming
  both the request schema and the output format assumption.
- Whatever happens (success or a specific rejection), the result feeds directly into the next
  planning round for the actual `00_Functions.R` / `01_Download.R` changes — this is
  intentionally not yet that plan.
