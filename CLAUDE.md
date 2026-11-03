# CLAUDE.MD -- ERA5 Weather Data Pipeline (France)

**Project:** ERA5 Weather Data Pipeline (France)
**Institution:** Université Paris-Dauphine – PSL
**Branch:** main

This is an R pipeline that downloads ERA5-Land reanalysis data for France via the `ecmwfr`
package, computes climate normals and derived indices (growing-season length, late-frost
events), and spatially aggregates the result to communes, *petites régions agricoles* (PRA), and
*régions agricoles* (RA). It is **not** a lecture-slide or Beamer/Quarto project — it was forked
from an academic Claude Code workflow template originally built around those, and this file has
been adapted accordingly. See [`.claude/references/era5-pipeline-knowledge-base.md`](.claude/references/era5-pipeline-knowledge-base.md)
for the full function registry and pipeline-stage detail; this file stays at the level a fresh
session needs first.

---

## Scope Discipline

**Do exactly what was asked — nothing adjacent.** Do not add README files, build scripts,
`.gitignore` edits, helper utilities, or extra tooling that was not requested. If an addition
looks valuable, **list it as a suggestion at the end** and let the user decide.

A request for a codebook is a request for a codebook. Delivering a codebook plus a README plus
build scripts plus gitignore edits means the user now has to review four things to accept one,
and the usual outcome is that all four get thrown away.

**Before adding anything not named in the request, ask.** One line is cheaper than a revert.

---

## Core Principles

- **Plan first** -- enter plan mode before non-trivial tasks; save plans to `quality_reports/plans/`
- **Verify after** -- run the affected R script(s) end-to-end and confirm output files land where expected, at the end of every task
- **Single source of truth** -- `script/00_Functions.R` is the authoritative function library; every pipeline stage sources it, never redefines a function locally
- **Quality gates** -- nothing ships below 80/100
- **[LEARN] tags** -- when corrected, save `[LEARN:category] wrong → right` to [MEMORY.md](MEMORY.md)

Cross-session context lives in [MEMORY.md](MEMORY.md); past plans, specs, and session logs are in [quality_reports/](quality_reports/).

**How we verify** — the references and rules that carry the verification discipline:

- [`verification-ladder.md`](.claude/references/verification-ladder.md) — the seven rungs, from *qualify the checker* to the external oracle, and how the review loop converges.
- [`external-oracle-process.md`](.claude/references/external-oracle-process.md) — running an independent frontier-model referee (Claude Code → GPT-5.6 Sol Pro) and adjudicating what it returns.
- [`provenance-and-ground-truth.md`](.claude/references/provenance-and-ground-truth.md) — naming and pinning your oracles, classifying divergence, and the clean-room boundary.
- [`review-fencing.md`](.claude/rules/review-fencing.md) — reviewer independence is a property of the environment, not an instruction: a neutral copy outside the checkout, prior verdicts withheld, and the answer keys the repo already commits fenced off.
- [`replication-protocol.md`](.claude/rules/replication-protocol.md) — once numeric claims from this data start appearing in a paper or slide deck, verify them against the `.rds` outputs before quoting them.

**How we write** — [`writing-with-ai.md`](.claude/rules/writing-with-ai.md): internal vs external-facing documents, why a model cannot make its own output stop reading as model output, and the human-readable standard for anything with your name on it.

**How we remember** — the record lives in the repo, not the transcript:

- [`progress-reports.md`](.claude/rules/progress-reports.md) — GitHub issues as defect memory, `quality_reports/` as work memory, `MEMORY.md` as lesson memory.
- [`issue-ledger.md`](.claude/rules/issue-ledger.md) — the evidence standard an issue must meet, and the seven-section closure comment.
- [`repo-hygiene.md`](.claude/rules/repo-hygiene.md) — **scratch must not become main.** Enforced by `check-repo-hygiene.py` on every commit.

**Scope of the slide/paper machinery in this repo:** `.claude/rules/content-invariants.md`
INV-1–INV-8 (palette sync, Beamer↔Quarto parity, TikZ-as-SVG, single bibliography, no `\pause`,
box-fatigue limits, motivation-before-formalism) are **dormant** here — there is no slide deck.
INV-9–INV-12 (R script invariants: `set.seed()` once, relative paths, transparent `ggsave()`
backgrounds, project theme) are **active** and apply to every script in `script/`.

---

## Folder Structure

```
ERA5_WeatherData_Claude/
├── CLAUDE.md                        # This file
├── .claude/                         # Rules, skills, agents, hooks
├── script/                          # The R pipeline (see table below) — deliberately
│                                     #   NOT "scripts/", which holds workflow infra below
├── scripts/                         # Workflow infra: backtest.sh, quality_score.py, checkers
├── data/                            # Gitignored — source/prepared/shapefiles/final
│   ├── source/                      #   Raw downloaded .nc files
│   ├── prepared/                    #   Intermediate .rds (per variable/statistic/period)
│   ├── shapefiles/                  #   communes / PRA / RA shapefiles
│   └── final/                       #   Spatially aggregated .rds outputs
├── output/                          # Figures (gitignored)
├── Copernicus_ERA5.qmd + _quarto.yml # Exploratory notebook, not a slide deck
├── quality_reports/                 # Plans, session logs, decision records
├── explorations/                    # Research sandbox (see rules)
└── templates/                       # Session log, quality report templates
```

---

## Commands

```bash
# Run a pipeline stage (see "Current Project State" below for what each does).
# Stage order matters: 01 -> 02 -> 03 -> 04 -> 05. 06 is exploratory, not a pipeline stage.
Rscript script/01_Download.R
Rscript script/02_WeatherNormals.R
Rscript script/03_Time_Aggreg.R
Rscript script/04_Spat_Aggreg.R
Rscript script/05_Join_Prepared_Data.R
# Every stage sources 00_Functions.R via dir$script <- here(dir$root, "script") — verified to
# resolve correctly now that the pipeline lives in a top-level script/ folder (2026-09-03).

# Render the exploratory Quarto notebook
quarto render Copernicus_ERA5.qmd

# Quality score for an R script
python scripts/quality_score.py script/01_Download.R

# Backtest: is the repo internally consistent and currently true?
# (surface-sync + skill-integrity + model-versions + links + spec-conformance + staleness + repo-hygiene + derived-counts + ledger-coverage + hook-battery)
# Run this after ANY change. Also runs in pre-commit and CI.
./scripts/backtest.sh
```

---

## Quality Thresholds (advisory)

| Score | Checkpoint | Meaning |
|-------|------|---------|
| 80 | Commit | Good enough to save |
| 90 | PR | Ready for deployment |
| 95 | Excellence | Aspirational |

Enforced by `/commit` (halts + asks for override) **and** — once you run `./scripts/install-hooks.sh` — by a real git pre-commit hook (`.githooks/pre-commit`) that runs the full backtest gate suite plus the quality (≥80) gate on every commit. Bypass sparingly with `SKIP_QUALITY_GATE=1` or `--no-verify`.

---

## Skills Quick Reference

This project is a data pipeline, not a slide deck or a paper (yet) — start with the data/reproducibility group. The full table of all skills lives in [README.md](README.md#skills-claudeskills).

- **Data / reproducibility (primary for this project):** `/data-analysis` `/review-r` `/audit-reproducibility` `/capture-environment` `/diagnose` `/differential-audit` `/blast-radius` `/disclosure-check`
- **Verification / rigor:** `/vaccinate` `/challenge` `/oracle-review` `/adjudicate-review` `/verify-artifact` `/credible-claims` `/deep-audit`
- **Meta / workflow:** `/commit` `/learn` `/checkpoint` `/context-status` `/coauthor-brief` `/triage-inbox`
- **Later phase — once writing up results:** `/data-management-plan` `/preregister` `/power-analysis` `/interview-me` `/lit-review` `/research-ideation` `/review-paper` `/verify-claims` `/proofread` `/humanize` `/submission-disclosures` `/replication-package`
- **Not applicable to this project (no slide deck exists):** `/create-lecture` `/compile-latex` `/deploy` `/qa-quarto` `/slide-excellence` `/syllabus` `/teach-from-paper` `/scaffold-exercises`, TikZ skills (`/extract-tikz`, `/new-diagram`)

---

## Data Directory Contract

| Variable (in `00_Functions.R`) | Path | Holds |
| --- | --- | --- |
| `dir$source` | `data/source/` | Raw downloaded `.nc` files, one subfolder per `variable/statistic` |
| `dir$prepared` | `data/prepared/` | Intermediate `.rds`: per-file weather data, climate normals, growing-season windows |
| `dir$sf` | `data/shapefiles/` | `communes.shp`, `codes_postaux.shp`, `pra.shp`, `ra.shp` — one explicitly-named shapefile per spatial aggregation level, listed in the `spatial_units` config table at the top of `04_Spat_Aggreg.R` |
| `dir$final` | `data/final/` | Spatially aggregated Parquet datasets, partitioned by year (communes / codes postaux / PRA / RA × yearly / quarterly / monthly / weekly ISO), and `wide/` joined tables from stage 05 |
| `dir$output` | `output/` | Figures |

All of `data/` and `output/` are gitignored — never propose committing raw or intermediate
climate data. Full function-by-function registry and pipeline dependencies:
[`.claude/references/era5-pipeline-knowledge-base.md`](.claude/references/era5-pipeline-knowledge-base.md).

---

## Current Project State

| Stage | Script | Purpose |
| --- | --- | --- |
| 1 | `script/01_Download.R` | Download ERA5 daily statistics (temperature, precipitation) via `ecmwfr` |
| 2 | `script/02_WeatherNormals.R` | Compute growing-season windows and climate normals (temperature + precipitation) over a reference period |
| 3 | `script/03_Time_Aggreg.R` | Build yearly/quarterly/monthly series, late-frost indices, and join to normals |
| 4 | `script/04_Spat_Aggreg.R` | Aggregate gridded data to communes (IDW) and PRA/RA (area-weighted) |
| 5 | `script/05_Join_Prepared_Data.R` | Join temperature + precipitation into one table per spatial level × frequency (unit × period rows) |
| 6 | `script/06_Playing_with_Data.R` | Exploratory analysis / plotting (not a pipeline stage) |

`00_Functions.R` is the shared function library sourced by every stage above. Stages 00–04 run
unmodified on both this PC and the Mac server the user also uses (unified 2026-09-03 — see
[`.claude/references/era5-pipeline-knowledge-base.md`](.claude/references/era5-pipeline-knowledge-base.md)
"Local/remote unification"). The Mac machine needs `ERA5_PROJECT_ROOT` set in its own
`~/.Renviron` (or an equivalent `here::here()`-detectable marker) for `dir$root` to resolve
there — see that section for the exact line.

**Setup:** copy `.Renviron.example` to `.Renviron` (gitignored, never committed) and set your
own `CDS_API_KEY` — `01_Download.R` reads it from there and fails fast if it's unset. Each
person running the pipeline uses their own key; never share one across users.
