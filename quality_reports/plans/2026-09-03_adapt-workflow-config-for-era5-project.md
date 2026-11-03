**Status:** DRAFT

# Context

This repository was forked from `pedrohcgs/claude-code-my-workflow`, an academic Claude Code
workflow template built around Beamer/Quarto lecture slides and econometrics papers. The user's
actual project is different in kind: an R pipeline that downloads ERA5-Land reanalysis data for
France via `ecmwfr`, computes climate normals and derived indices (growing-season windows, late
frost, warm/cold spells), and spatially aggregates the result to communes / *petites régions
agricoles* / *régions agricoles* using area-weighted and IDW methods.

The user has already deleted the template's Beamer/Quarto/Bibliography example files and dropped
in their real pipeline (`scripts/R/00_Functions.R` … `06_Playing_with_Data.R`,
`Copernicus_ERA5.qmd`, `_quarto.yml`, `ERA5_WeatherData.Rproj`). `CLAUDE.md`, however, is still
the untouched template: placeholders unfilled, and every section (folder structure, compile
commands, Beamer environments, Quarto CSS classes, project-state table) describes a slide deck
project that no longer exists here.

Goal of this session: make `CLAUDE.md` and the supporting `.claude/` configuration describe
*this* project accurately, so future sessions (and the plan-first / orchestrator workflow those
rules define) operate on correct assumptions instead of re-deriving context or silently ignoring
irrelevant instructions.

**Confirmed with the user before drafting this plan:**
- Project name: **"ERA5 Weather Data Pipeline (France)"**; Institution: **"Université
  Paris-Dauphine – PSL"**.
- Two functional code issues found during exploration are **flagged as follow-ups only**, not
  fixed in this session (see "Findings — not fixed, flagged for later" below).
- The generic template meta-docs (`README.md`, `CHANGELOG.md`, `TROUBLESHOOTING.md`,
  `CITATION.cff`, `guide/`) are **left untouched** this session.
- `CLAUDE.md` should foreground data/reproducibility skills now; paper/slide skills stay listed
  but de-emphasized as a later phase.

# Approach

## 1. Rewrite `CLAUDE.md` in place

Keep the file's overall shape (it's a reasonable structure) but replace every
section's *content* to match this project:

- **Header** — Project: "ERA5 Weather Data Pipeline (France)"; Institution: "Université
  Paris-Dauphine – PSL"; Branch: main (unchanged).
- **Folder Structure** — replace the Beamer/Quarto tree with the real one: `scripts/R/`
  (pipeline stages), `data/{source,prepared,shapefiles,final}/` (gitignored — confirm this stays
  documented as *not* committed), `output/`, `Copernicus_ERA5.qmd` + `_quarto.yml` (exploratory
  notebook, not a slide deck), `.claude/`, `quality_reports/`, `explorations/`, `templates/`.
- **Commands** — drop the XeLaTeX/bibtex/palette-sync block entirely (nothing in this project
  compiles LaTeX or has an SCSS theme). Replace with:
  - `Rscript scripts/R/0N_Stage.R` per pipeline stage, with a one-line note that stage order is
    `01 → 02 → 03 → 04 → 05 → 06` and each stage's header comment states its own preconditions.
  - `quarto render Copernicus_ERA5.qmd` for the exploratory notebook.
  - `./scripts/backtest.sh` (unchanged — still the repo-consistency gate suite).
  - `python scripts/quality_score.py scripts/R/<file>.R` for the R quality rubric (already
    generic, not path-restricted to Slides/Quarto — confirmed by reading `quality-gates.md`).
  - A one-line caveat next to the Rscript commands: *"`00_Functions.R` is currently sourced via
    a path that does not exist as written — see Known Issues below before assuming a stage runs
    end-to-end."* (Flags the bug without fixing it or overstating that these commands are
    verified-working.)
- **Palette contract paragraph** — remove (no LaTeX/SCSS theme in this project).
- **Beamer Custom Environments / Quarto CSS Classes tables** — remove; replace with two tables
  that capture real, recurring institutional knowledge for this project:
  - **Data Directory Contract**: `dir$source` (raw downloaded `.nc` files), `dir$prepared`
    (intermediate `.rds` per variable/statistic/period), `dir$sf` (shapefiles: communes, PRA,
    RA), `dir$final` (spatially aggregated outputs), `dir$output` (figures). One row each,
    pulled from `00_Functions.R`'s directory-list block.
  - A pointer table row linking to the new pipeline knowledge-base file (item 2 below) instead
    of inlining the full function registry into `CLAUDE.md` (keeps `CLAUDE.md` scannable).
- **Current Project State table** — replace with the actual 6-stage pipeline (script name, what
  it does, inputs it expects, outputs it writes), sourced from the header comments already in
  each script plus my own read of the code:

  | Stage | Script | Purpose |
  |---|---|---|
  | 1 | `01_Download.R` | Download ERA5 daily statistics via `ecmwfr` |
  | 2 | `02_WeatherNormals.R` | Compute growing-season windows + climate normals |
  | 3 | `03_Time_Aggreg.R` | Build yearly/quarterly/monthly series + late-frost indices, join to normals |
  | 4 | `04_Spat_Aggreg.R` | Aggregate to communes / PRA / RA |
  | 5 | `05_Join_Prepared_Data.R` | Rename + join monthly datasets into one wide table |
  | 6 | `06_Playing_with_Data.R` | Exploratory analysis / plotting |

- **Skills Quick Reference** — reorder so **Data / reproducibility** skills lead
  (`/data-analysis`, `/review-r`, `/audit-reproducibility`, `/capture-environment`, `/diagnose`,
  `/differential-audit`, `/blast-radius`), with a short note: *"This project is a data pipeline,
  not a slide deck — start here."* Keep the Slides/Papers/Verification groups listed below,
  labeled as available for the later paper/slide-writing phase, not deleted.
- **Beamer Custom Environments / Quarto CSS Classes** — see above, removed.
- **Scope note (new, short paragraph)** — states plainly that `.claude/rules/content-invariants.md`
  INV-1–INV-8 (slide-specific: palette sync, Beamer↔Quarto parity, TikZ-as-SVG, bibliography,
  `\pause`, box fatigue, motivation-before-formalism) are **dormant** for this project (no slides
  exist), while INV-9–INV-12 (R script invariants: `set.seed()`, relative paths, transparent
  `ggsave()` backgrounds, project theme) are **active**. This is one sentence in `CLAUDE.md`
  rather than edits scattered across `content-invariants.md`, so the generic rule file stays
  intact for anyone who later forks *this* repo back into a slide-producing project.
- **Quality Thresholds table** — unchanged (already generic and appropriate).

## 2. New file: `.claude/rules/era5-pipeline-knowledge-base.md`

`knowledge-base-template.md` is a lecture-course template (Notation Registry, Lecture
Progression) and doesn't fit a data pipeline — leave it untouched for other forkers. Add a new,
project-specific rule file instead, so the institutional knowledge in `00_Functions.R` (1,543
lines) doesn't have to be re-read from scratch every session:

- **Function registry** — one row per function in `00_Functions.R`, with purpose and key
  arguments: `download_era5_ecmwfr`, `extract_dates`, `process_era5_files`,
  `compute_temperature_normals_dt`, `compute_precipitation_normals_dt`, `spatial_agg_era5`,
  `compute_gsl_dt`, `compute_growing_season_windows`, `compute_late_frost_dt`,
  `compute_late_frost_intensity_dt`.
- **Pipeline stage order + dependencies** — same table as in `CLAUDE.md`, but with the actual
  file-naming conventions each stage expects from the previous one (e.g., `04_Spat_Aggreg.R`
  looks for `.rds` files matching `weather.*<start>_<end>` and excludes `communes|monthly|
  yearly|quarterly` from its own glob — worth recording exactly once).
- **Known Issues (flagged, not fixed)** — the two findings from this session (see below), dated,
  so nobody rediscovers them from scratch and so `/diagnose` or a future fix session has a
  starting point.
- **Referenced from `CLAUDE.md`** via the pointer row described above.

## 3. Findings — not fixed, flagged for later (per user's explicit choice)

Recorded in the new knowledge-base file's "Known Issues" table, not fixed this session:

1. **Path bug:** every pipeline script sets `dir$script <- here(dir$root, "script")` (singular)
   and then does `source(here(dir$script, "00_Functions.R"))`. The actual directory is
   `scripts/R/`. No `script/` directory exists in the repo. As written, `source()` should fail
   with a "file not found" unless something else is loading the functions first (e.g., they were
   sourced manually in an interactive session). Worth a `/diagnose` or a one-line fix
   (`dir$script <- here(dir$root, "scripts", "R")`) as a separate, explicit task.
2. **Hardcoded API keys:** `01_Download.R` line 40 and `Copernicus_ERA5.qmd` line 155 contain
   what look like live CDS/ECMWF API keys in plaintext, committed to git history. Recommend a
   follow-up task to move these to `.Renviron` (already gitignored) or the `keyring` package,
   and to consider whether the already-committed keys should be rotated.

## 4. Session logging

Per `.claude/rules/session-logging.md`, write the post-plan-approval session log to
`quality_reports/session_logs/2026-09-03_adapt-workflow-config.md` immediately after this plan
is approved, capturing goal/approach/rationale — before any edits are made.

## 5. Explicitly out of scope this session

- `README.md`, `CHANGELOG.md`, `TROUBLESHOOTING.md`, `CITATION.cff`, `guide/` — left as generic
  template docs per user's choice. Will surface as a one-line suggestion at the end of this
  session, not acted on.
- Any fix to `01_Download.R`, `Copernicus_ERA5.qmd`, or the `dir$script` bug — flagged only.
- Any edit to `.claude/rules/content-invariants.md`, `tikz-measurement.md`, or other
  slide-specific rule files — left dormant-but-intact, per the "Scope note" approach in §1
  rather than direct edits.

# Verification

- `CLAUDE.md` renders as valid Markdown and every placeholder (`[YOUR PROJECT NAME]`,
  `[YOUR INSTITUTION]`, `[YOUR_BIB_FILE]`-style brackets, example rows marked "delete when
  ready") is gone or deliberately replaced.
- `./scripts/backtest.sh` run after the edits, to confirm the config changes don't trip
  `check-repo-hygiene.py`, `check-links.py`, or `check-surface-sync.py` (e.g., no dangling links
  to a now-renamed section).
- Manually re-read the final `CLAUDE.md` end-to-end once to confirm it would let a fresh session
  correctly understand the project without re-reading all six R scripts.
