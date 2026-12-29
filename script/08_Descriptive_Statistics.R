#===============================================================================
# Description: Descriptive statistics of every variable in the outputs of
# 04_Spat_Aggreg.R, for ONE spatial level and ONE time frequency
#
# How to use this script:
# (i) In step 1), choose the spatial level, the frequency and the periods
# (ii) Then run the whole script
#
# One row per variable x statistic (daily_minimum / daily_mean / daily_maximum for
# temperature, daily_sum for precipitation), computed over all units and periods:
# N, number and share of NA, min, Q1, median, mean, Q3, max, sd.
#
# The `flag` column points at rows to look at; a flag is not necessarily an error:
#   ALL NA        no value at all
#   INFINITE      at least one infinite value
#   OUT OF RANGE  min or max outside the plausible range (columns range_low / range_high,
#                 set in step 3)
#   ALL ZERO      0 everywhere: normal for extreme temperature bins and thresholds
#                 (e.g. dd_above35), suspicious for anything else
#   CONSTANT      the same non-zero value everywhere
#   HAS NA        some missing values: normal for dates of events that did not happen
#
# Output files (output/descriptive_stats/):
#   descriptive_stats_<level>_<freq>_<period>_reference_<ref>.csv
#
# Reads a few columns at a time, so memory stays bounded.
#===============================================================================

# Clean memory
rm(list = ls())
gc()

# Directories + shared functions (00_Functions.R defines dir$*)
dir <- list()
dir$root <- if (nzchar(Sys.getenv("ERA5_PROJECT_ROOT"))) Sys.getenv("ERA5_PROJECT_ROOT") else here::here()
dir$script <- here::here(dir$root, "script")
source(here::here(dir$script, "00_Functions.R"))
pacman::p_load(arrow, data.table, dplyr)

#===============================================================================
# 1) Parameters ------
#===============================================================================

level <- "pra"       # "communes" / "codes_postaux" / "pra" / "ra"
freq  <- "yearly"    # "yearly" / "quarterly" / "monthly" / "weekly"

# Must match the outputs of 04_Spat_Aggreg.R
start_year <- 2023
end_year <- 2024
start_reference_year <- 2023
end_reference_year <- 2024

columns_per_read <- 25  # columns loaded together; lower it if memory runs out

#===============================================================================
# 2) Folders ------
#===============================================================================

run_tag <- sprintf("%d_%d_reference_%d_%d", start_year, end_year, start_reference_year, end_reference_year)
dataset_dir <- function(var) here::here(dir$final, sprintf("era5_%s_%s_%s_%s", var, level, freq, run_tag))

dir$descriptive <- here::here(dir$output, "descriptive_stats")
dir.create(dir$descriptive, recursive = TRUE, showWarnings = FALSE)

# Identifiers, time keys and labels: not weather variables
label_cols <- c("unit_id", "unit_label", "year", "month", "quarter", "week", "week_start",
                "freq", "variable", "statistic", "reference_period")

#===============================================================================
# 3) Plausible range of each group of variables ------
#
# The FIRST matching pattern applies. Patterns are tested on the column name
# without its "reference_" prefix, so a normal has the range of its variable.
# Wide physical limits for France: they catch wrong units (Kelvin, metres), sums
# taken for means and dates out of the calendar, not unusual weather.
#===============================================================================

days_max <- c(yearly = 366, quarterly = 92, monthly = 31, weekly = 7)[[freq]]
rain_max <- c(yearly = 4000, quarterly = 2000, monthly = 1000, weekly = 500)[[freq]]

ranges <- tribble(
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

#===============================================================================
# 4) Compute the statistics ------
#===============================================================================

describe_column <- function(z) {
  ok <- z[is.finite(z)]
  q <- if (length(ok)) quantile(ok, c(0, 0.25, 0.5, 0.75, 1), names = FALSE) else rep(NA_real_, 5)
  list(
    n = length(z), n_na = sum(is.na(z)), pct_na = 100 * mean(is.na(z)), n_infinite = sum(is.infinite(z)),
    min = q[1], q1 = q[2], median = q[3], mean = if (length(ok)) mean(ok) else NA_real_,
    q3 = q[4], max = q[5], sd = if (length(ok) > 1) sd(ok) else NA_real_
  )
}

results <- list()
for (var in c("temperature", "precipitation")) {

  if (!dir.exists(dataset_dir(var))) stop("Dataset not found, run 04_Spat_Aggreg.R first: ", dataset_dir(var))
  ds <- open_dataset(dataset_dir(var))
  value_cols <- setdiff(names(ds), label_cols)
  statistics <- if (var == "temperature") c("daily_minimum", "daily_mean", "daily_maximum") else "daily_sum"

  missing_stats <- setdiff(statistics, collect(distinct(ds, statistic))$statistic)
  if (length(missing_stats)) stop("Missing statistic in ", dataset_dir(var), ": ", paste(missing_stats, collapse = ", "))

  for (s in statistics) {
    message("Describing ", var, " / ", s, " (", length(value_cols), " variables)")
    for (cols in split(value_cols, ceiling(seq_along(value_cols) / columns_per_read))) {
      dt <- ds %>% filter(statistic == s) %>% dplyr::select(all_of(cols)) %>% collect()
      results[[length(results) + 1L]] <- rbindlist(lapply(cols, function(cc) {
        c(list(dataset = var, statistic = s, variable = cc), describe_column(dt[[cc]]))
      }))
      rm(dt); gc(verbose = FALSE)
    }
  }
}
stats <- rbindlist(results)

#===============================================================================
# 5) Compare with the plausible ranges and flag ------
#===============================================================================

range_row <- vapply(sub("^reference_", "", stats$variable), function(v) {
  hit <- which(vapply(ranges$pattern, grepl, logical(1), x = v))
  if (length(hit)) hit[1] else NA_integer_
}, integer(1), USE.NAMES = FALSE)

if (anyNA(range_row)) {
  stop("No plausible range defined in step 3 for: ", paste(unique(stats$variable[is.na(range_row)]), collapse = ", "))
}
stats[, `:=`(range_low = ranges$range_low[range_row], range_high = ranges$range_high[range_row])]

tol <- 1e-3 # values are stored as float32
stats[, flag := fcase(
  n_na == n,                                               "ALL NA",
  n_infinite > 0,                                          "INFINITE",
  min < range_low - tol | max > range_high + tol,          "OUT OF RANGE",
  min == 0 & max == 0,                                     "ALL ZERO",
  min == max,                                              "CONSTANT",
  n_na > 0,                                                "HAS NA",
  default = ""
)]

#===============================================================================
# 6) Save and print a summary ------
#===============================================================================

out_file <- here::here(dir$descriptive, sprintf("descriptive_stats_%s_%s_%s.csv", level, freq, run_tag))
options(width = 200) # keep each printed row on one line
num_cols <- c("pct_na", "min", "q1", "median", "mean", "q3", "max", "sd")
fwrite(copy(stats)[, (num_cols) := lapply(.SD, round, 4), .SDcols = num_cols], out_file)

cat("\n", nrow(stats), " rows saved to ", out_file, "\n\nRows per flag:\n", sep = "")
print(stats[, .N, by = .(dataset, statistic, flag = fifelse(flag == "", "(none)", flag))])

cat("\nFlagged variables, all-zero bins and thresholds left out:\n")
print(stats[flag != "" & !(flag == "ALL ZERO" & grepl("days_bin_|_above[0-9]+$", variable)),
            .(statistic, variable, pct_na = round(pct_na, 1), min, median, max, range_low, range_high, flag)],
      nrows = 500)
