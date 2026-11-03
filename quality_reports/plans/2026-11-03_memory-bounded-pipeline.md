# Plan — memory-bounded 02 / 03 / 04 for the 1970–2025 server run

**Status:** COMPLETED (2026-11-03) — verified on 2023–2024, see session log `2026-11-03_weekly-aggregation.md` round 3
**Date:** 2026-11-03

## Context

The 2023–2024 test (`declarative-swimming-oasis.md`, round 2) ran out of memory at stage 04 on the
31 GB PC; 03 peaked at ~30 GB for 2 years. Every stage loads the whole period at once, so memory
grows with the number of years. Measured on 2023–2024 and scaled to 56 years (6,561 cells):

- 03: all daily data for the period in memory (`03_Time_Aggreg.R:76–156`) → several hundred GB.
- 04: `readRDS` of the whole 03 file then `df[freq == fr]` copy (`00_Functions.R:1337/1345`):
  weekly temperature 1.6 GB (2 yr) → ~45 GB + copy; main temperature 2.4 GB → ~67 GB + copy.
- 02: percentile window join copies each daily row 15× (`00_Functions.R:553`) → ~130 GB per
  statistic for a 30-year reference; degree-day exposure (61 bin columns) ~38 GB + a joined copy.

Server: Apple M3 Ultra, 32 cores; RAM not stated (M3 Ultra ships with 96 GB minimum) — target a
peak well under 96 GB for a 30-year reference and any series length.

## Changes (results must be identical — max |diff| 0 against the current code)

1. **04** (done first, approved option 1): column chunks are bound as computed instead of
   `Reduce(merge)` over a list of all chunks; group alignment asserted per key column.
2. **03 year by year.** Normals loaded once. For each year `yr`: read only Dec `yr-1` … Jan `yr+1`
   (clamped to the period) — the buffer is needed for ISO weeks that cross New Year. Calendar
   aggregates (monthly / quarterly / yearly, growing season, late frost, spells) use `year == yr`
   (all are within-year by construction: spells are grouped by year, frost window March–June);
   weekly aggregates use `iso_year == yr`, complete weeks. Output: one folder per dataset with
   one `.rds` per year, e.g. `data/prepared/weather_temperature_<y1>_<y2>_reference_<r1>_<r2>/2023.rds`
   (intermediates stay `.rds`, per the user's earlier rule — *assumption, user can override*).
3. **04 reads one year at a time** from those folders. The all-NA column drop is decided over all
   years (a first light pass), so every year partition has the same columns, as today.
4. **02 by blocks of cells.** Raw daily files read once; all normals computed per block of
   `cells_per_block` contiguous (x, y) cells and bound in order — every normal is per cell, and
   contiguous sorted blocks reproduce the global `arrange(x, y, …)` order.

## Verification (2023–2024 test, leap year included)

- Back up current 2023–2024 02/03 outputs (`C:/era5bl/b2324/`) = baseline.
- New 02 with a small block size (several blocks) → each normals file identical to baseline.
- New 03 → per-year files bound = baseline files (sorted, max |diff| 0, same columns/types).
- 04 → 05; then the float32 / row-count checks of `verify_fixes_2324.R`; 04 monthly communes 2023
  vs the earlier 2023 double run within float32 bound. Peak memory per stage reported.
- Revert dates to 2020–2025; quality scores; knowledge base + session log. No commit.
