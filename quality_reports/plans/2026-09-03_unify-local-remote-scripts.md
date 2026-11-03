**Status:** DRAFT

# Context

`script/` currently holds two versions of stages 00–04: a local one (Windows PC, uses
`here::here()` throughout) and a `_remote` one (run on a Mac server, uses a hardcoded absolute
path `dir$root <- "/Users/lhenry/Data/ERA5_WeatherData/"` and `paste0()` instead of `here()`).
This was flagged as future work in the last session. The user has now asked for exactly one
script per stage that runs unmodified on both machines.

A full `diff` of each pair (00–04) found the differences fall into two kinds:

1. **Pure path-portability differences**, identical in every file: the `dir$root`/`dir$*`
   setup block, and every `here(...)` vs `paste0(...)` call built on it. This is mechanical and
   has one correct unification.
2. **Two substantive parameter differences** that are not portability at all — different
   variable/date-range choices — which would silently change scientific output if guessed
   wrong. Confirmed with the user before drafting this plan:
   - `02_WeatherNormals.R` reference period: **1971–01–01 to 2000–12–31** (matches the remote
     version and the `1971`/`2000` reference years already hardcoded in `04_Spat_Aggreg.R`; the
     local version's 2021–2024 was very likely a leftover fast-iteration test edit, per the
     user's confirmation).
   - `01_Download.R` date range: **1960-01-01 to 2025-12-31** (the user's explicit instruction,
     overriding both the local default of 1966–2019 and the remote's narrow Feb-1999 test
     window), with all 4 variable/statistic combinations active (matching local's fuller
     config — the remote's narrower active set was leftover ad hoc test state).

Everything else (00_Functions.R beyond the dir block, 03_Time_Aggreg.R, 04_Spat_Aggreg.R beyond
the dir block) is either identical or differs only in whitespace/line-wrapping — confirmed by
`diff -u` on every pair, not by inspection alone.

**A path-resolution mechanism was tested empirically before designing this plan**, not assumed:
`here(dir$root, "subfolder")` correctly resolves relative to an *explicitly overridden*
`dir$root`, even when it points somewhere `here()`'s own auto-detection would never find on its
own (verified with a scratch script comparing an overridden root against `here()`'s
auto-detected root — they produced different, each-correct results). This means a single
override-then-`here()` pattern can serve both machines without any hardcoded absolute path in
the committed script, honoring this project's own INV-10 ("no absolute paths" — see
`.claude/rules/content-invariants.md`, active for this repo per `CLAUDE.md`).

# Approach

## 1. Unified directory-setup block (used identically in all 5 files)

```r
# List directories
# dir$root resolves via ERA5_PROJECT_ROOT if set (needed on any machine where here::here()
# cannot auto-detect the project root, e.g. a checkout with no .Rproj/.git/.here marker),
# otherwise via here::here()'s own project-root detection. Verified empirically 2026-09-03:
# here(dir$root, ...) respects an overridden dir$root rather than silently using its own root.
dir <- list()
dir$root <- if (nzchar(Sys.getenv("ERA5_PROJECT_ROOT"))) {
  Sys.getenv("ERA5_PROJECT_ROOT")
} else {
  here::here()
}
dir$data     <- here(dir$root, "data")
dir$source   <- here(dir$data, "source")
dir$prepared <- here(dir$data, "prepared")
dir$script   <- here(dir$root, "script")
dir$output   <- here(dir$root, "output")
dir$sf       <- here(dir$data, "shapefiles")
dir$final    <- here(dir$data, "final")

# Create non existing directories
lapply(dir, function(i) dir.create(i, recursive = TRUE, showWarnings = FALSE))
```

Every file gets the **full** set (`sf`, `final` included, even in files where the local version
previously omitted them) — matches what `00_Functions.R` already creates anyway, so this is
consistency, not a behavior change.

`source(here(dir$script, "00_Functions.R"))` replaces every `source(paste0(dir$script, ...))`
call — same mechanism as above, so it resolves correctly on both machines.

**What this requires on the remote Mac machine** (documented for the user, not executed by me —
I have no access to that machine): either (a) add one line to that machine's `~/.Renviron`
(already gitignored, never committed) — `ERA5_PROJECT_ROOT=/Users/lhenry/Data/ERA5_WeatherData`
— or (b) confirm that directory already has a `.Rproj`, `.git`, or `.here` marker file that
`here::here()` can auto-detect. Given the remote directory name (`ERA5_WeatherData`, no
`_Claude` suffix) suggests it predates this fork, (a) is the safer bet and is recommended in the
final summary.

## 2. File-by-file merge plan

| File | Merge action |
|---|---|
| `00_Functions.R` | Apply the unified dir block. Rest of file is identical to `00_Functions_remote.R` except whitespace/line-wrapping — keep local's more readable multi-line formatting, no semantic changes. |
| `01_Download.R` | Unified dir block. Date range set to **1960-01-01 to 2025-12-31**. All 4 variable/statistic rows active (temperature mean/min/max, precipitation sum) — none commented out. |
| `02_WeatherNormals.R` | Unified dir block + unified `source()`. Reference period set to **1971-01-01 to 2000-12-31**. Every `here(dir$prepared, ...)` / `paste0(dir$prepared, ...)` save/read call unified to the `here()` form (both variants already do the same thing once `dir$prepared` itself is portable — only the wrapper function differed). |
| `03_Time_Aggreg.R` | Unified dir block + unified `source()`. No other differences found. |
| `04_Spat_Aggreg.R` | Unified dir block + unified `source()`. No other differences found. |

The hardcoded CDS/ECMWF API key in `01_Download.R` is left exactly as-is — still an explicitly
deferred, separate follow-up (per the last two sessions), not touched by this path-unification
task.

## 3. Delete the five `_remote.R` files

`00_Functions_remote.R`, `01_Download_remote.R`, `02_WeatherNormals_remote.R`,
`03_Time_Aggreg_remote.R`, `04_Spat_Aggreg_remote.R` — superseded by the unified files above,
which is the whole point of the task ("a single R script for each").

## 4. Update the knowledge-base reference file

`.claude/references/era5-pipeline-knowledge-base.md`:
- Remove the "Future Work: unify local and remote script variants" section — done.
- Update "Directory reorganization" to describe the `ERA5_PROJECT_ROOT` mechanism.
- Record the two resolved parameter decisions (reference period, download range) so a future
  session knows these were deliberate choices, not defaults nobody looked at.
- Keep the hardcoded-API-key row in Known Issues — still open.

# Verification

- `Rscript -e "parse(file = 'script/<name>.R')"` on all 5 unified files — syntax-checks without
  executing (no API calls, no multi-GB package stack needed).
- Re-run the empirical path-resolution test, this time against the **actual unified dir block**
  (not an isolated mock), twice: once with `ERA5_PROJECT_ROOT` unset (exercises the `here()`
  fallback) and once with it set to an arbitrary scratch path (exercises the override) —
  confirms both branches resolve `dir$script/00_Functions.R` to an existing file.
- `ls script/` to confirm only 5 files remain (no `_remote` siblings).
- Re-run `check-repo-hygiene.py` and `check-surface-sync.py` (same two checks relevant to this
  kind of change, per the last session).
