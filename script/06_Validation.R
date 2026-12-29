#===============================================================================
# Description: Validate the spatially aggregated outputs of 04_Spat_Aggreg.R, and
# check the raw daily data visually
#
# What it does (all results go to output/validation/):
#   Descriptive statistics table, computed first: one row per frequency x statistic x
#      variable at the chosen spatial level, over all units and periods: N, NA, min, Q1,
#      median, mean, Q3, max, sd. The `flag` column points at rows to look at; a flag is
#      not necessarily an error:
#        ALL NA / INFINITE   no value at all / at least one infinite value
#        OUT OF RANGE        min or max outside the plausible range (section 3)
#        ALL ZERO            normal for extreme temperature bins and thresholds (e.g.
#                            dd_above35), suspicious for anything else
#        CONSTANT            the same non-zero value everywhere
#        HAS NA              normal for dates of events that did not happen
#   0) Inventory of every Parquet dataset in data/final matching the run tag:
#      year partitions present, rows per year, rows per period constant over time.
#   1) Detailed checks at the chosen spatial level (default: codes postaux), year by year,
#      for every frequency (yearly / quarterly / monthly / weekly):
#        - structure: same units every year, no duplicated unit x period x statistic,
#          expected periods (ISO weeks with the right Monday), rows = units x stats x periods
#        - missing / infinite values
#        - temperature: day bins sum to the days in the period; min <= mean <= max;
#          tmin <= tmean <= tmax; plausible ranges; cold/hot days within [0, days];
#          degree days >= 0 and non-increasing in the threshold; statistic-invariant
#          columns identical across statistics; late frost; growing-season columns
#        - precipitation: wet + dry days = days in period; wet20 <= wet10 <= wet;
#          R99p <= R95p <= R90p; longest spells <= dry / wet days; plausible totals
#        - normals (reference_* columns) identical in every year
#        - additive variables: sum of months (quarters) = year
#   2) Time-series checks on the yearly panel: anomaly vs normals ~ 0 over the
#      reference period, France-wide trend, year-to-year jumps, unit-level outliers.
#   3) Figures: France-wide yearly series (PNG); a 10-year sample of weekly and monthly
#      series for a few postal codes (PNG + interactive HTML with hover values, to compare
#      with weather-station observations).
#   4) Visual check of the RAW daily data (data/source/) for one year: quarterly maps,
#      daily series at the grid cell nearest to Paris-Montsouris (year and one month),
#      yearly precipitation at the cells nearest to 10 weather stations.
#
# Output files (output/validation/):
#   descriptive_stats_<level>_<period>_reference_<ref>.csv
#   validation_results.csv     one row per check x dataset x year
#   validation_summary.csv     checks that FAILED or WARNED, aggregated over years
#   inventory_rows_per_year.csv
#   *.png, *.html           figures of the final data
#   *.pdf, precipitation_stations.csv   visual check of the raw data
#
# Reads Parquet a few columns (table) or one year (checks) at a time, so memory stays bounded.
#===============================================================================

# Clean memory
rm(list = ls())
gc()

# Directories + shared functions (00_Functions.R defines dir$*)
dir <- list()
dir$root <- if (nzchar(Sys.getenv("ERA5_PROJECT_ROOT"))) Sys.getenv("ERA5_PROJECT_ROOT") else here::here()
dir$script <- here::here(dir$root, "script")
source(here::here(dir$script, "00_Functions.R"))
pacman::p_load(arrow, data.table, lubridate, ggplot2, plotly, htmlwidgets, tidyverse, sf, rnaturalearth, rnaturalearthdata)

set.seed(20261106) # used only to draw the random postal codes for the figures

#===============================================================================
# 1) Parameters ------
#===============================================================================

start_year <- 2023
end_year <- 2024
start_reference_year <- 2023
end_reference_year <- 2024

level <- "codes_postaux"        # table and detailed checks: "codes_postaux" / "communes" / "pra" / "ra"
freqs <- c("yearly", "quarterly", "monthly", "weekly")
check_years <- start_year:end_year  # all years; e.g. c(1960, 1975, 1990, 2003, 2025) for a quick run

data_start <- as.Date(sprintf("%d-01-01", start_year)) # first / last day of the daily data,
data_end <- as.Date(sprintf("%d-12-31", end_year))     # used for the expected ISO weeks

columns_per_read <- 25  # descriptive table: columns loaded together; lower it if memory runs out

inventory_all_datasets <- TRUE  # step 0 over every level (only reads row counts)

# Figures: 10-year window and postal codes near Météo-France synoptic stations
plot_years <- max(2015, start_year):min(2024, end_year)
plot_units <- c(
  "75014" = "Paris-Montsouris",
  "29490" = "Brest-Guipavas",
  "67960" = "Strasbourg-Entzheim",
  "13700" = "Marseille-Marignane",
  "31700" = "Toulouse-Blagnac",
  "69500" = "Lyon-Bron",
  "59000" = "Lille (Lesquin station is nearby; 59810 is not in the postal-code layer)",
  "74400" = "Chamonix"
)
n_random_units <- 2  # plus this many postal codes drawn at random

# Visual check of the raw daily data (section 9)
raw_visual_check <- TRUE
raw_year <- 2023       # its files must be in data/source/
raw_month <- 7         # month shown day by day (7 = July)
station_lon <- 2.337   # Paris-Montsouris
station_lat <- 48.821

# Tolerances (values are stored as float32)
tol_days <- 0.01   # day counts
tol_val <- 1e-3    # temperatures, degree days, mm

dir$validation <- here(dir$output, "validation")
dir.create(dir$validation, recursive = TRUE, showWarnings = FALSE)

run_tag <- sprintf("%d_%d_reference_%d_%d", start_year, end_year, start_reference_year, end_reference_year)
ds_name <- function(var, lvl, freq) sprintf("era5_%s_%s_%s_%s", var, lvl, freq, run_tag)

#===============================================================================
# 2) Helpers ------
#===============================================================================

results <- list()

rec <- function(check, dataset, year, n_tested, n_fail, worst = NA_real_, status, note = "") {
  results[[length(results) + 1L]] <<- data.table(
    check = check, dataset = dataset, year = as.integer(year), n_tested = as.numeric(n_tested),
    n_fail = as.numeric(n_fail), worst = as.numeric(worst), status = status, note = note
  )
}

# ok: logical vector/matrix, TRUE = passes. NA entries are not counted.
chk <- function(check, dataset, year, ok, worst = NA_real_, note = "", warn_only = FALSE) {
  ok <- as.vector(ok)
  n_fail <- sum(!ok, na.rm = TRUE)
  status <- if (n_fail == 0) "PASS" else if (warn_only) "WARN" else "FAIL"
  if (!is.finite(worst)) worst <- NA_real_
  rec(check, dataset, year, sum(!is.na(ok)), n_fail, worst, status, note)
}

max_abs <- function(x) { x <- abs(x[is.finite(x)]); if (length(x)) max(x) else NA_real_ }

temp_stats <- c("daily_minimum", "daily_mean", "daily_maximum")

period_key <- c(yearly = NA, quarterly = "quarter", monthly = "month", weekly = "week")

days_in_period <- function(dt, freq, yr) {
  switch(freq,
    yearly    = rep(365 + leap_year(yr), nrow(dt)),
    quarterly = c(90 + leap_year(yr), 91, 92, 92)[dt$quarter],
    monthly   = unname(days_in_month(make_date(yr, dt$month, 1))),
    weekly    = rep(7, nrow(dt))
  )
}

# ISO weeks of ISO year yr whose 7 days all lie within the daily data
expected_weeks <- function(yr) {
  d <- seq(as.Date(sprintf("%d-12-20", yr - 1)), as.Date(sprintf("%d-01-10", yr + 1)), by = "day")
  mon <- d[lubridate::wday(d, week_start = 1) == 1 & lubridate::isoyear(d) == yr]
  mon <- mon[mon >= data_start & mon + 6 <= data_end]
  data.table(week = as.integer(lubridate::isoweek(mon)), week_start = mon)
}

n_periods <- function(freq, yr) switch(freq, yearly = 1L, quarterly = 4L, monthly = 12L,
                                       weekly = nrow(expected_weeks(yr)))

# dplyr verbs called explicitly: raster (loaded by 00_Functions.R) masks select()
read_year <- function(dir_ds, yr) {
  y <- as.integer(yr)
  as.data.table(dplyr::collect(dplyr::filter(open_dataset(dir_ds), year == y)))
}

# Columns that 03_Time_Aggreg.R joins on x, y, period only: same value on every statistic row
invariant_pattern <- "^(dd_above|days_above|late_frost|gsl_|gs_.*_(dd_above|days_above))"

# Columns where NA is legitimate (no event / no season), reported as INFO, not WARN.
# Since the NA-aware aggregation (plan 2026-11-06) a unit is NA only when ALL its cells are.
# late_frost_intensity_ddays is NA when the last spring frost has no warm spell before it
# (compute_late_frost_intensity_dt in 00_Functions.R), e.g. in mountain units.
legit_na_pattern <- "^(late_frost_(first|last)_doy|late_frost_last_spring_doy|late_frost_warm_spell_start|gsl_(start|end)_doy|late_frost_intensity_ddays)$"

#===============================================================================
# 3) Descriptive statistics table ------
#===============================================================================

# Plausible range of each group of variables. The FIRST matching pattern applies.
# Patterns are tested on the column name without its "reference_" prefix, so a
# normal has the range of its variable. Wide physical limits for France: they catch
# wrong units (Kelvin, metres), sums taken for means and dates out of the calendar,
# not unusual weather. days_max / rain_max: days and mm in one period.
plausible_ranges <- function(days_max, rain_max) tribble(
  ~pattern,                                          ~range_low, ~range_high,
  # Temperature
  "^(min|max|mean)$|_tmean$",                        -45,        48,            # degrees C
  "^sd$",                                            0,          20,            # degrees C
  "^(cold|hot)_days$|^days_bin_",                    0,          days_max,      # days
  "days_above[0-9]+$",                               0,          366,           # days
  "dd_above[0-9]+$",                                 0,          48 * days_max, # degree days
  "^late_frost_any$",                                0,          1,             # 0/1, averaged over cells
  "^late_frost_n_events$",                           0,          20,            # events
  "^late_frost_(first|last|last_spring)_doy$",       60,         182,           # day of year, March-June
  "^late_frost_warm_spell_start$",                   1,          366,           # day of year
  "^late_frost_intensity_ddays$",                    0,          3000,          # degree days
  "^gsl_days$|^gs_etccdi_avg_days$",                 0,          366,           # days
  "^gsl_start_doy$|^gs_etccdi_avg_start_doy$",       1,          366,           # day of year
  "^gsl_end_doy$|^gs_etccdi_avg_end_doy$",           183,        367,           # day of year, 367 = never closed, leap year
  # Precipitation
  "^(avg_)?(wet|dry|wet10mm|wet20mm)_days$",         0,          days_max,      # days
  "^Max_C[DW]D$",                                    0,          days_max,      # days
  "^(avg_)?total_precip_wet_days$|^R9[059]p$|_precip_total$", 0, rain_max,      # mm
  "^PREC0\\.9[059]P$",                               0,          300            # mm per day
)

describe_column <- function(z) {
  ok <- z[is.finite(z)]
  q <- if (length(ok)) quantile(ok, c(0, 0.25, 0.5, 0.75, 1), names = FALSE) else rep(NA_real_, 5)
  list(
    n = length(z), n_na = sum(is.na(z)), pct_na = 100 * mean(is.na(z)), n_infinite = sum(is.infinite(z)),
    min = q[1], q1 = q[2], median = q[3], mean = if (length(ok)) mean(ok) else NA_real_,
    q3 = q[4], max = q[5], sd = if (length(ok) > 1) sd(ok) else NA_real_
  )
}

# Descriptive table of one dataset (all its variables, by statistic)
describe_dataset <- function(var, freq) {
  ds <- open_dataset(here(dir$final, ds_name(var, level, freq)))
  id_cols <- c("unit_id", "unit_label", "year", "month", "quarter", "week", "week_start",
               "freq", "variable", "statistic", "reference_period")
  vars <- setdiff(names(ds), id_cols)
  out <- list()
  for (s in if (var == "temperature") temp_stats else "daily_sum") {
    message("Describing ", ds_name(var, level, freq), " / ", s, " (", length(vars), " variables)")
    for (cols in split(vars, ceiling(seq_along(vars) / columns_per_read))) {
      dt <- dplyr::collect(dplyr::select(dplyr::filter(ds, statistic == s), dplyr::all_of(cols)))
      out[[length(out) + 1L]] <- rbindlist(lapply(cols, function(cc) {
        c(list(freq = freq, dataset = var, statistic = s, variable = cc), describe_column(dt[[cc]]))
      }))
      rm(dt); gc(verbose = FALSE)
    }
  }
  out <- rbindlist(out)

  ranges <- plausible_ranges(
    days_max = c(yearly = 366, quarterly = 92, monthly = 31, weekly = 7)[[freq]],
    rain_max = c(yearly = 4000, quarterly = 2000, monthly = 1000, weekly = 500)[[freq]]
  )
  range_row <- vapply(sub("^reference_", "", out$variable), function(v) {
    hit <- which(vapply(ranges$pattern, grepl, logical(1), x = v))
    if (length(hit)) hit[1] else NA_integer_
  }, integer(1), USE.NAMES = FALSE)
  if (anyNA(range_row)) {
    stop("No plausible range defined in section 3 for: ", paste(unique(out$variable[is.na(range_row)]), collapse = ", "))
  }
  out[, `:=`(range_low = ranges$range_low[range_row], range_high = ranges$range_high[range_row])]

  out[, flag := fcase(
    n_na == n,                                           "ALL NA",
    n_infinite > 0,                                      "INFINITE",
    min < range_low - tol_val | max > range_high + tol_val, "OUT OF RANGE",
    min == 0 & max == 0,                                 "ALL ZERO",
    min == max,                                          "CONSTANT",
    n_na > 0,                                            "HAS NA",
    default = ""
  )]
  out[]
}

descriptive <- list()
for (freq in freqs) {
  for (var in c("temperature", "precipitation")) {
    if (!dir.exists(here(dir$final, ds_name(var, level, freq)))) next # recorded as FAIL in step 1
    descriptive[[paste(var, freq)]] <- describe_dataset(var, freq)
  }
}
descriptive <- rbindlist(descriptive)
if (nrow(descriptive) == 0L) stop("No dataset found for level '", level, "' and ", run_tag, ": run 04_Spat_Aggreg.R first")

round_cols <- c("pct_na", "min", "q1", "median", "mean", "q3", "max", "sd")
fwrite(copy(descriptive)[, (round_cols) := lapply(.SD, round, 4), .SDcols = round_cols],
       here(dir$validation, sprintf("descriptive_stats_%s_%s.csv", level, run_tag)))

options(width = 200) # keep each printed row on one line
cat("\n================ DESCRIPTIVE STATISTICS ================\n")
cat(nrow(descriptive), "rows. Rows per flag:\n")
print(dcast(descriptive[, .N, by = .(freq, flag = fifelse(flag == "", "(none)", flag))], flag ~ freq, value.var = "N", fill = 0))
cat("\nFlagged variables, all-zero bins and thresholds left out:\n")
print(descriptive[flag != "" & !(flag == "ALL ZERO" & grepl("days_bin_|_above[0-9]+$", variable)),
                  .(freq, statistic, variable, pct_na = round(pct_na, 1), min, median, max, range_low, range_high, flag)],
      nrows = 500)

#===============================================================================
# 4) Step 0 -- inventory of every dataset of the run ------
#===============================================================================

expected_units <- c(communes = 34955, codes_postaux = 5876, pra = 712, ra = 540) # from the shapefiles (handoff 2026-11-04)

inventory <- list()
inv_dirs <- list.dirs(dir$final, recursive = FALSE, full.names = TRUE)
inv_dirs <- inv_dirs[grepl(paste0("^era5_(temperature|precipitation)_.*_", start_year, "_", end_year, "_reference_"),
                           basename(inv_dirs))]
if (!inventory_all_datasets) inv_dirs <- inv_dirs[grepl(paste0("_", level, "_"), basename(inv_dirs))]

for (d in inv_dirs) {
  nm <- basename(d)
  message("Inventory: ", nm)
  freq <- regmatches(nm, regexpr("(yearly|quarterly|monthly|weekly)", nm))
  lvl <- sub(paste0("^era5_(temperature|precipitation)_(.*)_", freq, "_.*$"), "\\2", nm)
  cnt <- as.data.table(dplyr::collect(dplyr::count(open_dataset(d), year)))
  setorder(cnt, year)
  cnt[, periods := vapply(year, function(y) n_periods(freq, y), integer(1))]
  cnt[, rows_per_period := n / periods]
  cnt[, dataset := nm]
  inventory[[nm]] <- cnt

  missing_years <- setdiff(start_year:end_year, cnt$year)
  rec("inventory: all year partitions present", nm, NA, length(start_year:end_year), length(missing_years),
      status = if (length(missing_years)) "FAIL" else "PASS",
      note = if (length(missing_years)) paste("missing:", paste(range(missing_years), collapse = "-"), "(", length(missing_years), "years)") else "")
  rpp <- unique(round(cnt$rows_per_period, 6))
  rec("inventory: rows per period constant over years", nm, NA, nrow(cnt), length(rpp) - 1L,
      status = if (length(rpp) == 1L) "PASS" else "FAIL",
      note = paste("rows per period:", paste(head(rpp, 5), collapse = ", ")))

  # units in the first year vs the shapefile count
  y0 <- as.integer(min(cnt$year))
  n_units <- nrow(dplyr::collect(dplyr::distinct(dplyr::select(dplyr::filter(open_dataset(d), year == y0), unit_id))))
  rec("inventory: number of units (first year)", nm, y0, n_units,
      n_units - expected_units[[lvl]], status = "INFO",
      note = sprintf("%d units; %d expected from the handoff", n_units, expected_units[[lvl]]))
}
inventory <- rbindlist(inventory)
fwrite(inventory, here(dir$validation, "inventory_rows_per_year.csv"))

# Stage 05 (wide tables) for this run? Optional stage: INFO if absent
wide_dirs <- list.dirs(here(dir$final, "wide"), recursive = FALSE)
rec("inventory: stage 05 wide tables present", "wide/", NA, 16,
    16 - sum(grepl(run_tag, basename(wide_dirs))),
    status = if (sum(grepl(run_tag, basename(wide_dirs))) == 16) "PASS" else "INFO",
    note = sprintf("%d of 16 wide datasets found for %s", sum(grepl(run_tag, basename(wide_dirs))), run_tag))

#===============================================================================
# 5) Step 1 -- detailed checks, year by year ------
#===============================================================================

first_units <- list()  # units of the first checked year, per dataset
first_cols <- list()   # column names of the first checked year, per dataset
ref_snap <- list()     # reference_* columns of the first checked year, per dataset
agg <- list()          # sums of additive columns per unit x statistic x year, per var x freq
panel_temp <- list()   # yearly panel for step 2
panel_precip <- list()

for (yr in check_years) {
  for (var in c("temperature", "precipitation")) {
    for (freq in freqs) {

      nm <- ds_name(var, level, freq)
      d <- here(dir$final, nm)
      if (!dir.exists(d)) { rec("dataset exists", nm, yr, 1, 1, status = "FAIL"); next }
      message(sprintf("Checking %s / %s", yr, nm))

      dt <- read_year(d, yr)
      if (nrow(dt) == 0L) { rec("year partition non-empty", nm, yr, 1, 1, status = "FAIL"); next }

      pk <- period_key[[freq]]
      keys <- c("unit_id", "statistic", if (!is.na(pk)) pk)
      nd <- days_in_period(dt, freq, yr)
      stats_expected <- if (var == "temperature") temp_stats else "daily_sum"

      #--- 5.1 Structure ---------------------------------------------------------
      units <- sort(unique(dt$unit_id))
      if (is.null(first_units[[nm]])) first_units[[nm]] <- units
      diff_units <- c(setdiff(units, first_units[[nm]]), setdiff(first_units[[nm]], units))
      chk("units identical to first checked year", nm, yr, c(first_units[[nm]] %in% units, units %in% first_units[[nm]]),
          note = sprintf("%d units; %d differ", length(units), length(diff_units)))

      if (is.null(first_cols[[nm]])) first_cols[[nm]] <- names(dt)
      chk("columns identical to first checked year", nm, yr, identical(names(dt), first_cols[[nm]]))

      chk("statistics as expected", nm, yr, setequal(unique(dt$statistic), stats_expected),
          note = paste(sort(unique(dt$statistic)), collapse = ","))

      chk("no duplicated unit x period x statistic", nm, yr, !duplicated(dt, by = keys))

      exp_rows <- length(units) * length(stats_expected) * n_periods(freq, yr)
      chk("rows = units x statistics x periods", nm, yr, nrow(dt) == exp_rows,
          note = sprintf("%d rows, %d expected", nrow(dt), exp_rows))

      if (freq == "weekly") {
        got <- unique(dt[, .(week, week_start = as.Date(week_start))])
        ew <- expected_weeks(yr)
        bad <- fsetdiff(rbind(got, ew), fintersect(got, ew))
        chk("ISO weeks and Monday week_start as expected", nm, yr, nrow(bad) == 0L,
            note = sprintf("weeks %s; %d mismatching week/date pairs", paste(range(got$week), collapse = "-"), nrow(bad)))
      } else if (!is.na(pk)) {
        chk("periods as expected", nm, yr, setequal(unique(dt[[pk]]), seq_len(n_periods(freq, yr))))
      }

      #--- 5.2 Missing / infinite values -----------------------------------------
      label_cols <- c("unit_id", "unit_label", "month", "quarter", "week", "week_start", "freq",
                      "variable", "statistic", "reference_period", "year")
      value_cols <- setdiff(names(dt), label_cols)
      num_cols <- value_cols[vapply(dt[, ..value_cols], is.numeric, logical(1))]
      for (s in unique(dt$statistic)) {
        sub <- dt[statistic == s, ..num_cols]
        na_n <- vapply(sub, function(z) sum(is.na(z)), numeric(1))
        inf_n <- vapply(sub, function(z) sum(is.infinite(z)), numeric(1))
        expected_na <- grepl(legit_na_pattern, names(na_n))
        bad_na <- na_n[na_n > 0 & !expected_na]
        rec(sprintf("no NA in value columns [%s]", s), nm, yr, length(num_cols), length(bad_na),
            worst = if (length(bad_na)) max(bad_na) / nrow(sub) else 0,
            status = if (length(bad_na)) "WARN" else "PASS",
            note = if (length(bad_na)) paste(head(sprintf("%s:%d", names(bad_na), bad_na), 8), collapse = " ") else "")
        all_na <- names(na_n)[na_n == nrow(sub)]
        rec(sprintf("no all-NA column [%s]", s), nm, yr, length(num_cols), length(all_na),
            status = if (length(all_na)) "FAIL" else "PASS", note = paste(head(all_na, 8), collapse = " "))
        rec(sprintf("no infinite value [%s]", s), nm, yr, length(num_cols), sum(inf_n > 0),
            status = if (any(inf_n > 0)) "FAIL" else "PASS",
            note = paste(head(names(inf_n)[inf_n > 0], 8), collapse = " "))
        # False zeros: on yearly rows, a column that is 0 for every unit is an NA turned into 0
        # (bins, degree days and days above a threshold can legitimately be all 0, so skipped)
        if (freq == "yearly") {
          zc <- num_cols[!grepl("^(days_bin_|dd_above|gs_.*_(dd|days)_above|reference_days_bin_)", num_cols)]
          all_zero <- zc[vapply(sub[, ..zc], function(z) all(!is.na(z) & z == 0), logical(1))]
          rec(sprintf("no column identically 0 (false zeros) [%s]", s), nm, yr, length(zc), length(all_zero),
              status = if (length(all_zero)) "FAIL" else "PASS", note = paste(head(all_zero, 10), collapse = " "))
        }
      }
      if ("variable" %in% names(dt)) {
        chk("label columns filled", nm, yr, !is.na(dt$variable) & !is.na(dt$reference_period))
      }

      #--- 5.3 Reference columns identical in every year -------------------------
      ref_cols <- grep("^reference_", num_cols, value = TRUE)
      if (length(ref_cols)) {
        cur <- dt[, c(keys, ref_cols), with = FALSE]
        if (is.null(ref_snap[[nm]])) ref_snap[[nm]] <- cur
        m <- merge(ref_snap[[nm]], cur, by = keys, suffixes = c(".a", ".b"))
        dmax <- vapply(ref_cols, function(cc) max_abs(m[[paste0(cc, ".a")]] - m[[paste0(cc, ".b")]]), numeric(1))
        na_mis <- sum(vapply(ref_cols, function(cc) sum(xor(is.na(m[[paste0(cc, ".a")]]), is.na(m[[paste0(cc, ".b")]]))), numeric(1)))
        chk("normals (reference_*) identical across years", nm, yr,
            c(dmax <= tol_val | is.na(dmax), na_mis == 0), worst = max(c(dmax, 0), na.rm = TRUE),
            note = paste(head(names(dmax)[which(dmax > tol_val)], 5), collapse = " "))
      }

      #--- 5.4 Temperature --------------------------------------------------------
      if (var == "temperature") {

        bin_cols <- grep("^days_bin_", names(dt), value = TRUE)
        dd_cols <- sort(grep("^dd_above\\d{2}$", names(dt), value = TRUE))
        bsum <- rowSums(dt[, ..bin_cols])
        chk("day bins sum to days in period", nm, yr, abs(bsum - nd) <= tol_days, worst = max_abs(bsum - nd))
        chk("day bins >= 0", nm, yr, as.matrix(dt[, ..bin_cols]) >= -tol_days)

        chk("min <= mean <= max", nm, yr, c(dt$min <= dt$mean + tol_val, dt$mean <= dt$max + tol_val))
        chk("sd >= 0", nm, yr, dt$sd >= -tol_val)
        chk("plausible range: -45 <= min, max <= 48 C", nm, yr, c(dt$min >= -45, dt$max <= 48),
            worst = max(c(-45 - min(dt$min, na.rm = TRUE), max(dt$max, na.rm = TRUE) - 48)),
            note = sprintf("min %.1f, max %.1f", min(dt$min, na.rm = TRUE), max(dt$max, na.rm = TRUE)))
        for (cc in intersect(c("cold_days", "hot_days"), names(dt)))
          chk(sprintf("%s within [0, days]", cc), nm, yr, dt[[cc]] >= -tol_days & dt[[cc]] <= nd + tol_days)

        # tmin <= tmean <= tmax (period means of the daily statistics)
        w <- dcast(dt, as.formula(paste(paste(setdiff(keys, "statistic"), collapse = "+"), "~ statistic")),
                   value.var = "mean")
        if (all(temp_stats %in% names(w)))
          chk("mean of tmin <= tmean <= tmax", nm, yr,
              c(w$daily_minimum <= w$daily_mean + tol_val, w$daily_mean <= w$daily_maximum + tol_val),
              worst = max(c(w$daily_minimum - w$daily_mean, w$daily_mean - w$daily_maximum), na.rm = TRUE))

        # statistic-invariant columns: identical on every statistic row
        inv_cols <- grep(invariant_pattern, num_cols, value = TRUE)
        if (length(inv_cols)) {
          pkeys <- setdiff(keys, "statistic")
          blocks <- lapply(temp_stats, function(s) setorderv(dt[statistic == s, c(pkeys, inv_cols), with = FALSE], pkeys))
          same_keys <- all(vapply(blocks[-1], function(b) identical(b[, ..pkeys], blocks[[1]][, ..pkeys]), logical(1)))
          spread <- if (same_keys) max(vapply(blocks[-1], function(b)
            max_abs(as.matrix(b[, ..inv_cols]) - as.matrix(blocks[[1]][, ..inv_cols])), numeric(1)), na.rm = TRUE) else Inf
          chk("invariant columns identical across statistics", nm, yr, same_keys && spread <= tol_val, worst = spread)
        }

        # checks on statistic-invariant columns: one statistic is enough
        iv <- dt[statistic == "daily_minimum"]
        ndi <- days_in_period(iv, freq, yr)
        if (length(dd_cols)) {
          D <- as.matrix(iv[, ..dd_cols])
          chk("degree days >= 0", nm, yr, D >= -tol_val)
          chk("degree days non-increasing in threshold", nm, yr, D[, -ncol(D)] >= D[, -1] - tol_val,
              worst = max(D[, -1] - D[, -ncol(D)], na.rm = TRUE))
          chk("dd_above(k) - dd_above(k+1) <= days in period", nm, yr, D[, -ncol(D)] - D[, -1] <= ndi + tol_val)
        }
        if ("late_frost_any" %in% names(iv)) {
          chk("late_frost_any within [0, 1]", nm, yr, iv$late_frost_any >= -tol_val & iv$late_frost_any <= 1 + tol_val)
          chk("late_frost_any <= late_frost_n_events", nm, yr, iv$late_frost_any <= iv$late_frost_n_events + tol_val)
          chk("late frost first doy <= last doy", nm, yr, iv$late_frost_first_doy <= iv$late_frost_last_doy + tol_val)
          # 03 writes NA when there is no event, and spatial_agg_era5 averages over cells
          # with a value only (weighted_mean_na), so a value < 1 means an NA became 0
          chk("late frost doy within [1, 366]", nm, yr,
              c(iv$late_frost_first_doy >= 1, iv$late_frost_last_doy <= 366),
              note = sprintf("%d rows with first doy < 1 (no-event NA turned into 0?)",
                             sum(iv$late_frost_first_doy < 1, na.rm = TRUE)))
        }
        if (freq == "yearly") {
          chk("gsl_days within [0, 366]", nm, yr, iv$gsl_days >= -tol_days & iv$gsl_days <= 366 + tol_days,
              note = sprintf("range %.1f-%.1f", min(iv$gsl_days, na.rm = TRUE), max(iv$gsl_days, na.rm = TRUE)))
          chk("gsl start doy <= end doy", nm, yr, iv$gsl_start_doy <= iv$gsl_end_doy + tol_val,
              note = sprintf("%d rows with gsl_end_doy < 1 (NA turned into 0?)",
                             sum(iv$gsl_end_doy < 1, na.rm = TRUE)))
          # 03 sets gsl_end_doy = last doy + 1 for a season that never closes, so at cell
          # level gsl_days = end - start; after spatial averaging the identity holds only
          # where every cell of the unit had a season (cells without one have NA start/end)
          chk("gsl_days = gsl_end_doy - gsl_start_doy", nm, yr,
              abs(iv$gsl_days - (iv$gsl_end_doy - iv$gsl_start_doy)) <= 0.5, warn_only = TRUE,
              worst = max_abs(iv$gsl_days - (iv$gsl_end_doy - iv$gsl_start_doy)),
              note = "WARN expected only where some cells of the unit have no growing season")
          if ("late_frost_intensity_ddays" %in% names(iv))
            chk("late frost intensity >= 0", nm, yr, iv$late_frost_intensity_ddays >= -tol_val)
          win_len <- c(mar_oct = 245, apr_oct = 214, mar_aug = 184, apr_sep = 183, etccdi = 366)
          for (g in names(win_len)) {
            ga <- sort(grep(sprintf("^gs_%s_days_above\\d{2}$", g), names(iv), value = TRUE))
            gd <- sort(grep(sprintf("^gs_%s_dd_above\\d{2}$", g), names(iv), value = TRUE))
            if (length(ga)) chk(sprintf("gs_%s days_above <= window length", g), nm, yr,
                                as.matrix(iv[, ..ga]) <= win_len[[g]] + tol_days & as.matrix(iv[, ..ga]) >= -tol_days)
            if (length(gd)) {
              G <- as.matrix(iv[, ..gd])
              chk(sprintf("gs_%s dd non-increasing in threshold", g), nm, yr, G[, -ncol(G)] >= G[, -1] - tol_val)
              chk(sprintf("gs_%s dd <= annual dd", g), nm, yr, G <= as.matrix(iv[, ..dd_cols]) + tol_val)
            }
          }
          gm <- grep("^gs_.*_tmean$", names(dt), value = TRUE)
          if (length(gm)) chk("growing-season mean temp within [-20, 35] C", nm, yr,
                              as.matrix(dt[, ..gm]) >= -20 & as.matrix(dt[, ..gm]) <= 35)
        }

        # additive columns, for the month/quarter vs year comparison
        add_spec <- c(bin_cols, intersect(c("dd_above00", "dd_above10", "dd_above20", "dd_above30",
                                            "late_frost_n_events"), names(dt)))
        a <- dt[, lapply(.SD, sum), by = .(unit_id, statistic), .SDcols = add_spec][, year := yr]
        agg[[paste(var, freq)]][[as.character(yr)]] <- a

        if (freq == "yearly") {
          panel_temp[[as.character(yr)]] <- dt[, .(unit_id, unit_label, statistic, year = yr, min, mean, max,
                                                   reference_mean, cold_days, hot_days,
                                                   reference_cold_days, reference_hot_days,
                                                   dd_above10, gsl_days, late_frost_n_events)]
        }
      }

      #--- 5.5 Precipitation ------------------------------------------------------
      if (var == "precipitation") {
        chk("wet + dry days = days in period", nm, yr, abs(dt$wet_days + dt$dry_days - nd) <= tol_days,
            worst = max_abs(dt$wet_days + dt$dry_days - nd))
        chk("0 <= wet20 <= wet10 <= wet days", nm, yr,
            c(dt$wet20mm_days >= -tol_days, dt$wet20mm_days <= dt$wet10mm_days + tol_days,
              dt$wet10mm_days <= dt$wet_days + tol_days))
        chk("precipitation on wet days >= 0", nm, yr, dt$total_precip_wet_days >= -tol_val)
        chk("0 <= R99p <= R95p <= R90p", nm, yr,
            c(dt$R99p >= -tol_val, dt$R99p <= dt$R95p + tol_val, dt$R95p <= dt$R90p + tol_val))
        chk("R90p <= precipitation on wet days", nm, yr, dt$R90p <= dt$total_precip_wet_days + tol_val,
            warn_only = TRUE, note = "can fail where the 90th percentile of daily precipitation is < 1 mm")
        chk("longest dry spell <= dry days", nm, yr, dt$Max_CDD <= dt$dry_days + tol_days & dt$Max_CDD >= -tol_days)
        chk("longest wet spell <= wet days", nm, yr, dt$Max_CWD <= dt$wet_days + tol_days & dt$Max_CWD >= -tol_days)
        cap <- c(yearly = 4000, quarterly = 2000, monthly = 1000, weekly = 500)[[freq]]
        lo <- if (freq == "yearly") 200 else 0
        chk(sprintf("plausible precipitation on wet days: [%d, %d] mm", lo, cap), nm, yr,
            dt$total_precip_wet_days >= lo & dt$total_precip_wet_days <= cap,
            note = sprintf("range %.1f-%.1f mm", min(dt$total_precip_wet_days, na.rm = TRUE),
                           max(dt$total_precip_wet_days, na.rm = TRUE)))
        if (freq == "yearly") {
          for (g in grep("^gs_.*_precip_total$", names(dt), value = TRUE))
            chk(sprintf("%s <= annual precipitation (+ <1 mm on dry days)", g), nm, yr,
                dt[[g]] >= -tol_val & dt[[g]] <= dt$total_precip_wet_days + dt$dry_days + tol_val)
        }
        add_spec <- c("wet_days", "dry_days", "total_precip_wet_days", "wet10mm_days", "wet20mm_days", "R95p")
        a <- dt[, lapply(.SD, sum), by = .(unit_id, statistic), .SDcols = add_spec][, year := yr]
        agg[[paste(var, freq)]][[as.character(yr)]] <- a

        if (freq == "yearly") {
          panel_precip[[as.character(yr)]] <- dt[, .(unit_id, unit_label, year = yr, total_precip_wet_days,
                                                     wet_days, reference_avg_wet_days,
                                                     reference_avg_total_precip_wet_days)]
        }
      }
      rm(dt); gc(verbose = FALSE)
    }
  }
}

#--- 5.6 Sum of months / quarters / ISO weeks vs the year ---------------------------
for (var in c("temperature", "precipitation")) {
  y <- rbindlist(agg[[paste(var, "yearly")]])
  if (!nrow(y)) next
  for (freq in c("quarterly", "monthly", "weekly")) {
    s <- rbindlist(agg[[paste(var, freq)]])
    if (!nrow(s)) next
    cols <- intersect(setdiff(names(s), c("unit_id", "statistic", "year")), names(y))
    # ISO years differ from calendar years: for weekly, compare late frost only (spring events)
    if (freq == "weekly") cols <- intersect(cols, "late_frost_n_events")
    if (!length(cols)) next
    m <- merge(y, s, by = c("unit_id", "statistic", "year"), suffixes = c(".y", ".s"))
    for (cc in cols) {
      dif <- m[[paste0(cc, ".s")]] - m[[paste0(cc, ".y")]]
      tol <- if (grepl("days|events", cc)) tol_days * 10 else tol_val * 100
      chk(sprintf("sum of %s periods = yearly: %s", freq, cc), ds_name(var, level, freq), NA,
          abs(dif) <= tol, worst = max_abs(dif), warn_only = (freq == "weekly"))
    }
  }
}

#===============================================================================
# 6) Step 2 -- time-series checks on the yearly panel ------
#===============================================================================

panel_temp <- rbindlist(panel_temp)
panel_precip <- rbindlist(panel_precip)
ref_years <- start_reference_year:end_reference_year

if (nrow(panel_temp)) {
  nm <- ds_name("temperature", level, "yearly")

  # Every unit present in every checked year
  cnt <- panel_temp[statistic == "daily_minimum", .N, by = unit_id]
  chk("panel: each unit observed in every checked year", nm, NA, cnt$N == length(check_years))

  # Anomaly vs normals averages ~0 over the reference period (all three statistics)
  if (all(ref_years %in% check_years)) {
    bias <- panel_temp[year %in% ref_years,
                       .(bias = mean(mean - reference_mean)), by = .(unit_id, statistic)]
    chk("mean anomaly over reference period ~ 0 (|bias| <= 0.05 C)", nm, NA, abs(bias$bias) <= 0.05,
        worst = max_abs(bias$bias))
    # reference_cold_days / reference_hot_days = mean of cold_days / hot_days over the reference period
    bias_ch <- panel_temp[year %in% ref_years,
                          .(cold = mean(cold_days - reference_cold_days), hot = mean(hot_days - reference_hot_days)),
                          by = .(unit_id, statistic)]
    chk("cold / hot days anomaly over reference period ~ 0 (|bias| <= 0.01 day)", nm, NA,
        c(abs(bias_ch$cold) <= 0.01, abs(bias_ch$hot) <= 0.01), worst = max_abs(c(bias_ch$cold, bias_ch$hot)))
    # cold / hot days use the 10th / 90th daily percentiles of the reference period:
    # over that period they should average ~10% of the days (36.5 per year)
    ch <- panel_temp[year %in% ref_years, .(cold = mean(cold_days), hot = mean(hot_days)), by = .(unit_id, statistic)]
    for (s in temp_stats) {
      x <- ch[statistic == s]
      chk(sprintf("cold / hot days ~ 10%% of days over reference period, in [30, 43] [%s]", s), nm, NA,
          c(x$cold >= 30 & x$cold <= 43, x$hot >= 30 & x$hot <= 43), warn_only = TRUE,
          note = sprintf("mean cold %.1f, mean hot %.1f days/yr", mean(x$cold), mean(x$hot)))
    }
  }

  # France-wide series (unweighted mean over units)
  nat <- panel_temp[, .(mean = mean(mean, na.rm = TRUE)), by = .(year, statistic)]
  for (s in temp_stats) {
    ns <- nat[statistic == s][order(year)]
    fit <- lm(mean ~ year, data = ns)
    trend <- 10 * coef(fit)[["year"]]
    hottest <- head(ns[order(-mean)]$year, 5)
    rec(sprintf("France-wide trend [%s]", s), nm, NA, nrow(ns), NA, worst = trend, status = "INFO",
        note = sprintf("%.2f C/decade; hottest years: %s", trend, paste(hottest, collapse = ", ")))
    jumps <- diff(ns$mean)
    chk(sprintf("France-wide year-to-year change <= 1.5 C [%s]", s), nm, NA, abs(jumps) <= 1.5,
        worst = max_abs(jumps), warn_only = TRUE,
        note = if (any(abs(jumps) > 1.5)) paste("after", paste(ns$year[-1][abs(jumps) > 1.5], collapse = ",")) else "")
    # residual check for breaks: a year far from its own trend line
    res <- residuals(fit)
    chk(sprintf("France-wide residual from trend <= 3 sd [%s]", s), nm, NA, abs(res) <= 3 * sd(res),
        worst = max_abs(res / sd(res)), warn_only = TRUE,
        note = if (any(abs(res) > 3 * sd(res))) paste("years", paste(ns$year[abs(res) > 3 * sd(res)], collapse = ",")) else "")
  }

  # Unit-level outliers: a unit-year far from the unit's own series
  z <- panel_temp[, .(year, z = (mean - mean(mean)) / sd(mean)), by = .(unit_id, statistic)]
  chk("unit-year yearly mean within 4 sd of the unit's series", nm, NA, abs(z$z) <= 4,
      worst = max_abs(z$z), warn_only = TRUE,
      note = if (any(abs(z$z) > 4, na.rm = TRUE)) paste("years:", paste(sort(unique(z[abs(z) > 4]$year)), collapse = ",")) else "")
}

if (nrow(panel_precip)) {
  nm <- ds_name("precipitation", level, "yearly")
  if (all(ref_years %in% check_years)) {
    bias <- panel_precip[year %in% ref_years,
                         .(wet = mean(wet_days - reference_avg_wet_days),
                           tot = mean(total_precip_wet_days - reference_avg_total_precip_wet_days)), by = unit_id]
    chk("wet days anomaly over reference period ~ 0 (|bias| <= 0.1 day)", nm, NA, abs(bias$wet) <= 0.1,
        worst = max_abs(bias$wet))
    chk("precipitation anomaly over reference period ~ 0 (|bias| <= 1 mm)", nm, NA, abs(bias$tot) <= 1,
        worst = max_abs(bias$tot))
  }
  natp <- panel_precip[, .(tot = mean(total_precip_wet_days)), by = year][order(year)]
  rec("France-wide precipitation on wet days", nm, NA, nrow(natp), NA, status = "INFO",
      note = sprintf("mean %.0f mm/yr; driest %s; wettest %s", mean(natp$tot),
                     paste(head(natp[order(tot)]$year, 3), collapse = ","),
                     paste(head(natp[order(-tot)]$year, 3), collapse = ",")))
  z <- panel_precip[, .(year, z = (total_precip_wet_days - mean(total_precip_wet_days)) / sd(total_precip_wet_days)), by = unit_id]
  chk("unit-year precipitation within 5 sd of the unit's series", nm, NA, abs(z$z) <= 5,
      worst = max_abs(z$z), warn_only = TRUE)
}

#===============================================================================
# 7) Write results ------
#===============================================================================

results <- rbindlist(results)
fwrite(results, here(dir$validation, "validation_results.csv"))

summary_tab <- results[status %in% c("FAIL", "WARN"),
                       .(years_flagged = .N, n_fail = sum(n_fail, na.rm = TRUE),
                         worst = suppressWarnings(max(worst, na.rm = TRUE)),
                         example_year = year[1], note = note[1]),
                       by = .(status, check, dataset)][order(status, dataset, check)]
fwrite(summary_tab, here(dir$validation, "validation_summary.csv"))

cat("\n================ VALIDATION SUMMARY ================\n")
print(results[, .N, by = status])
cat("\nINFO:\n")
print(results[status == "INFO", .(check, dataset, note)], nrows = 200)
cat("\nFAIL / WARN (aggregated over years):\n")
print(summary_tab, nrows = 500)

#===============================================================================
# 8) Figures ------
#===============================================================================

# 8.1 France-wide yearly series
if (nrow(panel_temp)) {
  p_nat <- ggplot(nat, aes(year, mean, colour = statistic)) +
    geom_line() + geom_point(size = 0.8) +
    geom_smooth(method = "lm", se = FALSE, linewidth = 0.4, linetype = "dashed") +
    labs(x = NULL, y = "°C", colour = NULL,
         title = sprintf("France-wide yearly temperature (unweighted mean of %s)", level)) +
    theme_minimal(base_size = 11) + theme(legend.position = "bottom")
  ggsave(here(dir$validation, "france_yearly_temperature.png"), p_nat, width = 9, height = 5, bg = "transparent")
}
if (nrow(panel_precip)) {
  p_natp <- ggplot(natp, aes(year, tot)) + geom_col(fill = "steelblue") +
    labs(x = NULL, y = "mm", title = "France-wide yearly precipitation on wet days (>= 1 mm)") +
    theme_minimal(base_size = 11)
  ggsave(here(dir$validation, "france_yearly_precipitation.png"), p_natp, width = 9, height = 4, bg = "transparent")
}

# 8.2 Sample of postal codes, 10 years
d_tw <- here(dir$final, ds_name("temperature", level, "weekly"))
py1 <- as.integer(plot_years[1])
all_labels <- unique(dplyr::collect(dplyr::distinct(dplyr::select(
  dplyr::filter(open_dataset(d_tw), year == py1), unit_label)))$unit_label)
missing_units <- setdiff(names(plot_units), all_labels)
if (length(missing_units)) message("Postal codes not found, dropped: ", paste(missing_units, collapse = ", "))
plot_units <- plot_units[names(plot_units) %in% all_labels]
rand <- sample(setdiff(all_labels, names(plot_units)), n_random_units)
plot_units <- c(plot_units, setNames(rep("random draw", length(rand)), rand))

read_plot <- function(var, freq) {
  yrs <- as.integer(plot_years)
  codes <- names(plot_units)
  as.data.table(dplyr::collect(dplyr::filter(open_dataset(here(dir$final, ds_name(var, level, freq))),
                                             year %in% yrs, unit_label %in% codes)))
}

stat_lab <- c(daily_minimum = "Tmin", daily_mean = "Tmean", daily_maximum = "Tmax")
unit_lab <- function(u) sprintf("%s (%s)", u, plot_units[u])

prep_plot <- function(freq) {
  t <- read_plot("temperature", freq)
  p <- read_plot("precipitation", freq)
  add_period <- function(x) {
    x <- copy(x)
    if (freq == "weekly") {
      x[, date := as.Date(week_start)]
      x[, period := sprintf("week %d-W%02d (%s to %s)", year, week, format(date), format(date + 6))]
    } else {
      x[, date := lubridate::make_date(year, month, 1)]
      x[, period := format(date, "%Y-%m")]
    }
    x[, unit := unit_lab(unit_label)]
    x
  }
  t <- add_period(t)
  p <- add_period(p)
  t[, stat := stat_lab[statistic]]
  t[, hover := sprintf("<b>%s</b><br>%s<br>%s (mean of daily values): %.2f °C<br>lowest: %.2f / highest: %.2f °C",
                       unit, period, stat, mean, min, max)]
  p[, hover := sprintf("<b>%s</b><br>%s<br>precip. on wet days (>= 1 mm): %.1f mm<br>wet days: %.1f / dry days: %.1f",
                       unit, period, total_precip_wet_days, wet_days, dry_days)]
  list(t = t[order(unit, stat, date)], p = p[order(unit, date)])
}

for (freq in c("weekly", "monthly")) {
  pd <- prep_plot(freq)

  # static PNG
  p_t <- ggplot(pd$t, aes(date, mean, colour = stat)) + geom_line(linewidth = 0.3) +
    facet_wrap(~unit, ncol = 2) +
    scale_colour_manual(values = c(Tmin = "#2b8cbe", Tmean = "grey30", Tmax = "#e34a33")) +
    labs(x = NULL, y = "°C", colour = NULL,
         title = sprintf("%s temperature, %d-%d", tools::toTitleCase(freq), min(plot_years), max(plot_years))) +
    theme_minimal(base_size = 10) + theme(legend.position = "bottom")
  ggsave(here(dir$validation, sprintf("sample_%s_temperature.png", freq)), p_t, width = 11, height = 12, bg = "transparent")
  p_p <- ggplot(pd$p, aes(date, total_precip_wet_days)) + geom_col(fill = "steelblue", width = if (freq == "weekly") 6 else 25) +
    facet_wrap(~unit, ncol = 2) +
    labs(x = NULL, y = "mm", title = sprintf("%s precipitation on wet days, %d-%d",
                                             tools::toTitleCase(freq), min(plot_years), max(plot_years))) +
    theme_minimal(base_size = 10)
  ggsave(here(dir$validation, sprintf("sample_%s_precipitation.png", freq)), p_p, width = 11, height = 12, bg = "transparent")

  # interactive HTML: one legend entry per postal code x series; first unit shown, others one click away
  cols <- c(Tmin = "#2b8cbe", Tmean = "#444444", Tmax = "#e34a33")
  first_unit <- unique(pd$t$unit)[1]
  fig_t <- plot_ly()
  for (u in unique(pd$t$unit)) for (s in names(cols)) {
    x <- pd$t[unit == u & stat == s]
    fig_t <- add_trace(fig_t, data = x, x = ~date, y = ~mean, type = "scatter", mode = "lines+markers",
                       marker = list(size = 3), line = list(width = 1, color = cols[[s]]),
                       name = paste(u, s), legendgroup = u, text = ~hover, hoverinfo = "text",
                       visible = if (u == first_unit) TRUE else "legendonly")
  }
  fig_p <- plot_ly()
  for (u in unique(pd$p$unit)) {
    x <- pd$p[unit == u]
    fig_p <- add_trace(fig_p, data = x, x = ~date, y = ~total_precip_wet_days, type = "bar",
                       name = paste(u, "precip."), legendgroup = u, text = ~hover, hoverinfo = "text",
                       textposition = "none", visible = if (u == first_unit) TRUE else "legendonly")
  }
  fig <- plotly::subplot(fig_t, fig_p, nrows = 2, shareX = TRUE, heights = c(0.62, 0.38), titleY = TRUE) |>
    plotly::layout(title = sprintf("ERA5-Land %s series by postal code, %d-%d (click legend entries to show other codes)",
                           freq, min(plot_years), max(plot_years)),
           yaxis = list(title = "°C"), yaxis2 = list(title = "mm"),
           xaxis = list(rangeslider = list(visible = FALSE)), hovermode = "closest")

  out_html <- here(dir$validation, sprintf("sample_%s_series.html", freq))
  # self-contained needs pandoc: use Quarto's bundled copy if RStudio's is not on the path
  if (!rmarkdown::pandoc_available() && nzchar(Sys.which("quarto"))) {
    qp <- file.path(dirname(Sys.which("quarto")), "tools")
    if (file.exists(file.path(qp, "pandoc.exe")) || file.exists(file.path(qp, "pandoc"))) Sys.setenv(RSTUDIO_PANDOC = qp)
  }
  if (rmarkdown::pandoc_available()) {
    saveWidget(fig, out_html, selfcontained = TRUE)
  } else {
    saveWidget(fig, out_html, selfcontained = FALSE, libdir = "html_libs")
  }
}

#===============================================================================
# 9) Visual check of the raw daily data ------
#
# Maps and series drawn from the downloaded daily files (data/source/), for one
# year, to compare ERA5-Land with weather-station records. Independent of the
# spatial level and of the run tag. Skipped if raw_visual_check is FALSE.
#===============================================================================

if (raw_visual_check) {

raw_params <- tribble(
  ~variable,        ~statistic,
  "2m_temperature", "daily_minimum",
  "2m_temperature", "daily_maximum",
  "total_precipitation", "daily_sum"
)
raw_start <- make_date(raw_year, 1, 1)
raw_end <- make_date(raw_year, 12, 31)

#===============================================================================
# 9.1) Combine all ncdf files in a dataframe to get all daily observations 
# in a single object and then compute monthly, quarterly and yearly aggregates
# for temperature and precipitation ------
#===============================================================================

# Loop for each row in params
weather_list <- raw_params %>%
  # filter(variable %in% c("total_precipitation")) %>% 
  mutate(
    output = map2(variable, statistic, ~{
      # 1) Process ERA5 files
      df_weather <- process_era5_files(
        source_dir = dir$source,
        variable = .x,
        statistic = .y,
        start_date = raw_start,
        end_date = raw_end
      ) %>%
        do.call(rbind, .) %>%
        mutate(variable = .x, statistic = .y)
    })
  )

temperature_min_df <- weather_list %>%
  filter(variable == "2m_temperature", statistic == "daily_minimum") %>%
  dplyr::select(output) %>%
  unnest(cols = output) %>%
  mutate(
    temp_C = `2m_temperature_daily_minimum` - 273.15
  ) %>% 
  dplyr::select(x, y, date, variable, statistic, file, temp_C)

temperature_max_df <- weather_list %>%
  filter(variable == "2m_temperature", statistic == "daily_maximum") %>%
  dplyr::select(output) %>%
  unnest(cols = output) %>%
  mutate(
    temp_C = `2m_temperature_daily_maximum` - 273.15,
    file_tmax = file
  ) %>% 
  dplyr::select(x, y, date, variable, statistic, file, temp_C)

# Merge all temperature statistics into one wide daily table
temperature_df <- temperature_min_df %>%
  bind_rows(temperature_max_df) %>% 
  mutate(
    year = year(date),
    quarter = quarter(date),
    month = month(date),
    day = day(date),
    doy = yday(date)
  )

precipitation_df <- weather_list %>% 
  filter(variable == "total_precipitation") %>% 
  dplyr::select(output) %>%
  unnest(cols= output) %>% 
  mutate(
    year = year(date),
    quarter = quarter(date),
    month = month(date),
    day = day(date),
    doy = yday(date)
  )

#===============================================================================
# 9.2) Map average of weather variables over quarter for France on a given year---
#===============================================================================

# ---- 1. Contour de la France metropolitaine (habillage des cartes) ----------
france_sf <- ne_countries(scale = "medium", country = "France", returnclass = "sf") |>
  st_crop(xmin = -6, xmax = 10, ymin = 41, ymax = 52)  # exclut les DROM-COM

# ---- 2. Fonction generique : carte trimestrielle -----------------------------
# df          : tibble avec x, y, quarter, (statistic), et value_col
# value_col   : nom (chaine) de la colonne a moyenner, ex. "temp_C"
# legend_lab  : titre de la legende
plot_quarterly_map <- function(df, value_col, legend_lab, palette = "viridis") {
  
  group_vars <- c("x", "y", "quarter")
  has_multi_stat <- "statistic" %in% names(df) && n_distinct(df$statistic) > 1
  if (has_multi_stat) group_vars <- c(group_vars, "statistic")
  
  df_q <- df |>
    group_by(across(all_of(group_vars))) |>
    summarise(value = mean(.data[[value_col]], na.rm = TRUE), .groups = "drop") |>
    mutate(quarter_lab = paste0("T", quarter))
  
  p <- ggplot(df_q, aes(x = x, y = y, fill = value)) +
    geom_tile() +
    geom_sf(data = france_sf, inherit.aes = FALSE, fill = NA,
            colour = "black", linewidth = 0.3) +
    coord_sf(xlim = range(df_q$x), ylim = range(df_q$y), expand = FALSE) +
    scale_fill_viridis_c(option = palette, name = legend_lab) +
    labs(x = NULL, y = NULL) +
    theme_minimal(base_size = 11) +
    theme(panel.grid = element_blank(),
          strip.text = element_text(face = "bold"),
          axis.text.x = element_text(size = 7, angle = 45, hjust = 1))
  
  if (has_multi_stat) {
    p <- p + facet_grid(statistic ~ quarter_lab)
  } else {
    p <- p + facet_wrap(~quarter_lab, nrow = 2)
  }
  p
}

# ---- 3. Temperature (moyenne des min/max journaliers, par trimestre) --------
p_temp <- plot_quarterly_map(
  temperature_df,
  value_col  = "temp_C",
  legend_lab = "Temperature\nmoyenne (\u00b0C)"
)
if (interactive()) print(p_temp)
ggsave(here(dir$validation, "cartes_trimestrielles_temperature.pdf"), p_temp,
       width = 9, height = 7, device = cairo_pdf)

# ---- 4. Precipitations (cumul journalier moyen, par trimestre) --------------
p_precip <- plot_quarterly_map(
  precipitation_df,
  value_col  = "total_precipitation_daily_sum",
  legend_lab = "Precipitations\nmoyennes (mm/j)"
)
if (interactive()) print(p_precip)
ggsave(here(dir$validation, "cartes_trimestrielles_precipitations.pdf"), p_precip,
       width = 9, height = 4.5, device = cairo_pdf)

#===============================================================================
# 9.3) Time series of daily observations of weather variable for a single cell over one year---
#===============================================================================

# ---- 0. Coordonnees de la station de reference -------------------------------
# station_lon, station_lat : voir la section 1 (Parameters)

# ---- 1. Cellule de grille la plus proche (distance euclidienne lon/lat) -----
nearest_cell <- temperature_df |>
  distinct(x, y) |>
  mutate(dist = sqrt((x - station_lon)^2 + (y - station_lat)^2)) |>
  slice_min(dist, n = 1)

cat("Cellule retenue : x =", nearest_cell$x, ", y =", nearest_cell$y,
    " (distance =", round(nearest_cell$dist, 3), "\u00b0)\n")

# ---- 2. Extraction de la serie et mise en forme (min / max) -----------------
ts_df <- temperature_df |>
  semi_join(nearest_cell, by = c("x", "y")) |>
  mutate(stat_lab = case_when(
    str_detect(statistic, regex("min", ignore_case = TRUE)) ~ "Minimum",
    str_detect(statistic, regex("max", ignore_case = TRUE)) ~ "Maximum",
    TRUE ~ statistic
  ))

prec_df <- precipitation_df |> 
  semi_join(nearest_cell, by = c("x", "y")) 

# ---- 3. Graphique -------------------------------------------------------------
p_ts <- ggplot(ts_df, aes(x = date, y = temp_C, colour = stat_lab)) +
  geom_line(linewidth = 0.4) +
  scale_colour_manual(values = c("Minimum" = "#2c7bb6", "Maximum" = "#d7191c"),
                      name = NULL) +
  scale_x_date(date_breaks = "1 month", date_labels = "%b") +
  labs(
    title    = "Temperatures journalieres - cellule la plus proche de Paris-Montsouris",
    subtitle = paste0("x = ", nearest_cell$x, ", y = ", nearest_cell$y),
    x = NULL, y = "Temperature (\u00b0C)"
  ) +
  theme_minimal(base_size = 11) +
  theme(legend.position = "top")

if (interactive()) print(p_ts)
ggsave(here(dir$validation, "serie_montsouris_temperature.pdf"), p_ts,
       width = 10, height = 5, device = cairo_pdf)

p_prec <- ggplot(prec_df, aes(x = date, y = total_precipitation_daily_sum)) +
  geom_line(linewidth = 0.4) +
  scale_x_date(date_breaks = "1 month", date_labels = "%b") +
  labs(
    title    = "Cumul de précipitations journalières - cellule la plus proche de Paris-Montsouris",
    subtitle = paste0("x = ", nearest_cell$x, ", y = ", nearest_cell$y),
    x = NULL, y = "Précipitations (mm/j)"
  ) +
  theme_minimal(base_size = 11) +
  theme(legend.position = "top")

if (interactive()) print(p_prec)
ggsave(here(dir$validation, "serie_montsouris_precipitation.pdf"), p_prec,
       width = 10, height = 5, device = cairo_pdf)


#===============================================================================
# 9.4) Time series of daily observations of weather variable for a single cell over one month---
#===============================================================================


mois_labels <- c("janvier", "fevrier", "mars", "avril", "mai", "juin",
                 "juillet", "aout", "septembre", "octobre", "novembre",
                 "decembre")
mois_nom <- mois_labels[raw_month]

# ---- 2. Temperature : min/max journaliers du mois, valeurs annotees ---------
temp_month <- temperature_df |>
  semi_join(nearest_cell, by = c("x", "y")) |>
  filter(year == raw_year, month == raw_month) |>
  mutate(stat_lab = case_when(
    str_detect(statistic, regex("min", ignore_case = TRUE)) ~ "Minimum",
    str_detect(statistic, regex("max", ignore_case = TRUE)) ~ "Maximum",
    TRUE ~ statistic
  ))

n_days <- max(temp_month$day, na.rm = TRUE)

p_temp_month <- ggplot(temp_month, aes(x = day, y = temp_C, colour = stat_lab)) +
  geom_line(linewidth = 0.5) +
  geom_point(size = 1.6) +
  geom_text(aes(label = round(temp_C, 1)), vjust = -1, size = 2.6,
            show.legend = FALSE) +
  scale_colour_manual(values = c("Minimum" = "#2c7bb6", "Maximum" = "#d7191c"),
                      name = NULL) +
  scale_x_continuous(breaks = 1:n_days, limits = c(0.5, n_days + 0.5),
                     expand = expansion(mult = 0.02)) +
  labs(
    title    = paste0("Temperatures journalieres - ", mois_nom, " ", raw_year),
    subtitle = paste0("Cellule la plus proche de Paris-Montsouris (x = ",
                      nearest_cell$x, ", y = ", nearest_cell$y, ")"),
    x = paste0("Jour de ", mois_nom), y = "Temperature (\u00b0C)"
  ) +
  theme_minimal(base_size = 11) +
  theme(legend.position = "top")

if (interactive()) print(p_temp_month)
ggsave(here(dir$validation, paste0("zoom_", mois_nom, "_temperature.pdf")), p_temp_month,
       width = 11, height = 5, device = cairo_pdf)

# ---- 3. Precipitations : cumul journalier du mois, valeurs annotees ---------
precip_month <- precipitation_df |>
  semi_join(nearest_cell, by = c("x", "y")) |>
  filter(year == raw_year, month == raw_month)

p_precip_month <- ggplot(precip_month,
                         aes(x = day, y = total_precipitation_daily_sum)) +
  geom_col(fill = "#2c7bb6", width = 0.7) +
  geom_text(aes(label = round(total_precipitation_daily_sum, 1)),
            vjust = -0.4, size = 2.6) +
  scale_x_continuous(breaks = 1:n_days, limits = c(0.5, n_days + 0.5),
                     expand = expansion(mult = 0.02)) +
  labs(
    title    = paste0("Precipitations journalieres - ", mois_nom, " ", raw_year),
    subtitle = paste0("Cellule la plus proche de Paris-Montsouris (x = ",
                      nearest_cell$x, ", y = ", nearest_cell$y, ")"),
    x = paste0("Jour de ", mois_nom), y = "Precipitations (mm)"
  ) +
  theme_minimal(base_size = 11)

if (interactive()) print(p_precip_month)
ggsave(here(dir$validation, paste0("zoom_", mois_nom, "_precipitations.pdf")), p_precip_month,
       width = 11, height = 5, device = cairo_pdf)

#===============================================================================
# 9.5) Table for aggregated precipitations over a given year for 10 cells close to ten weather stations
#===============================================================================


# ---- 0. Stations de reference (a adapter librement) --------------------------
  stations_ref <- tribble(
    ~station,                 ~lon,    ~lat,
    "Paris-Montsouris",        2.337,  48.821,
    "Lille-Lesquin",           3.097,  50.570,
    "Strasbourg-Entzheim",     7.640,  48.550,
    "Brest-Guipavas",         -4.412,  48.444,
    "Rennes-Saint-Jacques",   -1.734,  48.069,
    "Bordeaux-Merignac",      -0.691,  44.831,
    "Toulouse-Blagnac",        1.379,  43.629,
    "Marseille-Marignane",     5.216,  43.437,
    "Lyon-Bron",                4.947,  45.728,
    "Clermont-Ferrand",        3.149,  45.786
  )

# ---- 1. Cellule de grille la plus proche pour chaque station -----------------
grid_cells <- precipitation_df |> distinct(x, y)

nearest_cells <- stations_ref |>
  rowwise() |>
  mutate(
    cellule = grid_cells |>
      mutate(dist_deg = sqrt((x - lon)^2 + (y - lat)^2)) |>
      slice_min(dist_deg, n = 1) |>
      list()
  ) |>
  ungroup() |>
  unnest(cellule)

# ---- 2. Cumul annuel des precipitations, par cellule --------------------------
precip_cumulee_cellule <- precipitation_df |>
  group_by(x, y, year) |>
  filter(total_precipitation_daily_sum > 1) |> 
  summarise(
    precip_cumulee_mm = sum(total_precipitation_daily_sum, na.rm = TRUE),
    n_jours_observes  = n(),
    .groups = "drop"
  )

# ---- 3. Table finale : une ligne par station -----------------------------------
precip_stations_france <- nearest_cells |>
  left_join(precip_cumulee_cellule, by = c("x", "y")) |>
  arrange(year, station) |>
  dplyr::select(station, lon, lat, x, y, dist_deg, year, precip_cumulee_mm, n_jours_observes)

cat("\nRaw data: precipitation on days > 1 mm at the grid cells nearest to 10 stations,", raw_year, "\n")
print(precip_stations_france, n = Inf)
fwrite(precip_stations_france, here(dir$validation, "precipitation_stations.csv"))

}

message("Validation done. Results in ", dir$validation)
