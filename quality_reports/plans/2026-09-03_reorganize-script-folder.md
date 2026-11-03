**Status:** DRAFT

# Context

Every local pipeline script (`00_Functions.R` through `06_Playing_with_Data.R`) sets
`dir$script <- here(dir$root, "script")` (singular) and then does
`source(here(dir$script, "00_Functions.R"))`. No `script/` directory exists at the repo root —
the actual code lives in `scripts/R/` — so this `source()` call should fail as written. This was
flagged as a "Known Issue" in the previous session rather than fixed, at the user's request.

The user has now decided how to fix it: physically relocate the R pipeline to a new top-level
`script/` folder, rather than editing the `dir$script` line in six files. Investigating *why*
the local code already looks for `script/` explains the choice — the `*_remote.R` variants,
which the user runs on a Mac server, already use exactly this convention
(`dir$script <- paste0(dir$root, "script/")`), just against a hardcoded absolute path
(`/Users/lhenry/Data/ERA5_WeatherData/`) instead of `here()`. Moving the local code to `script/`
aligns the two environments' folder layout — a real step toward the user's stated longer-term
goal of eventually running one shared script on both machines — and requires **zero R code
edits**, since every local script already expects that exact folder name.

**Confirmed with the user before finalizing this plan:**
- Keep the existing `scripts/` folder (workflow infrastructure: `backtest.sh`,
  `quality_score.py`, the checkers, etc.) **exactly as named**. Renaming it to `other_script`
  would touch ~90 files (CI workflows, the git pre-commit hook, nearly every skill/rule/agent,
  and the README/guide/CHANGELOG the user asked to leave untouched last session) for no
  mechanical benefit — `script/` and `scripts/` are different strings, so there is no actual
  path collision for the R code either way.
- The five `*_remote.R` files move into the same new `script/` folder, side by side with their
  local counterparts — matching how they already sit today in `scripts/R/`.
- Unifying the local and remote script variants into one script that runs on both machines is
  explicitly **future work**, not part of this plan. This plan only records the scoping facts
  needed to start that task later.

# Approach

## 1. Move the R pipeline to a new top-level `script/` folder

Move these 12 files from `scripts/R/` to a new `script/` directory at the repo root (plain
`mv` — all are currently untracked, so there is no git history to preserve with `git mv`):

- `00_Functions.R`, `01_Download.R`, `02_WeatherNormals.R`, `03_Time_Aggreg.R`,
  `04_Spat_Aggreg.R`, `05_Join_Prepared_Data.R`, `06_Playing_with_Data.R`
- `00_Functions_remote.R`, `01_Download_remote.R`, `02_WeatherNormals_remote.R`,
  `03_Time_Aggreg_remote.R`, `04_Spat_Aggreg_remote.R`

Remove the now-empty `scripts/R/` directory afterward. The `scripts/` folder itself (backtest.sh,
quality_score.py, check-*.py, etc.) is untouched — this is a pure sibling addition, not a rename.

No R code changes are needed: every local script's `dir$script <- here(dir$root, "script")`
already resolves correctly once the folder exists at that name.

## 2. Update the two files this session already authored to point at `script/`

Both were written in the previous session and currently say `scripts/R/`:

- `CLAUDE.md` — the Commands block (`Rscript scripts/R/01_Download.R` etc.), the folder-structure
  tree, the "Current Project State" table, and the now-obsolete "Known Issue" callout about the
  `dir$script` bug (replace with a note that it's fixed, plus a pointer to the new Future Work
  note about remote/local unification).
- `.claude/references/era5-pipeline-knowledge-base.md` — the directory contract table
  (`dir$script` row), the pipeline-stage table's script paths, and the "Known Issues" table
  (remove the now-fixed path-bug row; keep the hardcoded-API-key row, since that's still
  unfixed and out of scope here).

## 3. Do not touch the other ~30 files that mention `scripts/R/`

These are the template's own skills, rules, agents, README, guide, and CHANGELOG describing
`scripts/R/` as their **generic default convention** for where R analysis scripts go (e.g.
`/data-analysis`'s own description). They are not wrong about the template's default — this
project has just deliberately deviated from it, and `CLAUDE.md` is where that deviation is
recorded for any skill that reads project context before acting.

## 4. Record the remote/local unification scoping as future work (not executed now)

Add a short "Future Work" note (in `era5-pipeline-knowledge-base.md`, replacing the fixed
path-bug row) capturing what a later unification task will need to deal with, so it doesn't
have to be re-discovered:

- The `*_remote.R` files use `dir$root <- "/Users/lhenry/Data/ERA5_WeatherData/"` (a hardcoded
  absolute macOS path) and `paste0()` throughout, instead of `here::here()` and relative paths
  like the local scripts — so they are not portable to Windows as written, and would break if
  the remote checkout ever moved.
- The hardcoded CDS/ECMWF API key (`key_loic`, already flagged) also appears verbatim in the
  remote variants — a single fix should cover both once undertaken.
- Aside from the path style, the remote and local scripts are close to identical (per the user)
  — a real unification candidate once path handling is reconciled (e.g. both converge on
  `here::here()`, which resolves correctly on any machine the repo is cloned to).

# Verification

- After the move, confirm path resolution actually works — not just by eyeballing the code, but
  by running a throwaway R snippet from the scratchpad (never committed) that mimics the
  `dir$script` setup with `here::here()` and checks `file.exists()` against the new location,
  without invoking the full `pacman::p_load()` package stack.
- `ls script/` and `ls scripts/R/` (the latter should no longer exist) to confirm the move
  landed cleanly.
- Re-run the three checks that matter for this kind of change: `check-repo-hygiene.py` (numbered
  pipeline stages in a new top-level folder shouldn't trip anything), `check-links.py` (confirm
  no new broken links from the `CLAUDE.md` / reference-file path updates), and
  `check-surface-sync.py` (confirm no new count drift, since no new `.claude/rules/` file is
  being added this time).
- Re-read the updated `CLAUDE.md` and `era5-pipeline-knowledge-base.md` end-to-end once to
  confirm they no longer describe the path bug as unresolved.
