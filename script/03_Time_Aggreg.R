#===============================================================================
# Description: Create yearly, quarterly and monthly weather data
# And combine with climate normals from the chosen reference period
# How to use this script:
# (i) In step 1), specify your variable, your period of data, and your reference period for climate normals
# Note that climat normals files for that periods must have been previously generated using script "02_WeatherNormals.R"
# (ii) Then, all steps of the script can be executed, and data will be saved in dir$prepared
#===============================================================================

# Clean memory 
rm(list=ls())
gc()

# Load package
if (!require("pacman")) install.packages("pacman")
pacman::p_load(ecmwfr, tidyverse, dplyr, purrr, terra, maps, here, ncdf4, raster, 
               climate, devtools, lubridate, sf, sp, rnaturalearth, 
               rnaturalearthdata, Matrix, slider, data.table, ggplot2, viridis)

# List directories
dir <- list()
dir$root <- if (nzchar(Sys.getenv("ERA5_PROJECT_ROOT"))) {
  Sys.getenv("ERA5_PROJECT_ROOT")
} else {
  here::here()
}
dir$data <- here(dir$root, "data") # Folder for data
dir$source <- here(dir$data, "source") # Folder for original data files
dir$prepared <- here(dir$data, "prepared") # Folder for prepared/created data files
dir$script <- here(dir$root, "script") # Folder for code analyses
dir$output <- here(dir$root, "output") # Folder for created figures
dir$sf <- here(dir$data, "shapefiles")
dir$final <- here(dir$data, "final")

# Create non existing directories
lapply(dir, function(i) dir.create(i, recursive = T, showWarnings = F))


# Execute script "00_Functions.R" to load functions
source(here(dir$script, "00_Functions.R"))

#===============================================================================
# 1) First precise what weather statistic you want, specify your
# period of weather analysis, and specifying your climate historical reference period------
#===============================================================================

params <- tribble( # Comment to remove statistics you don't want
  ~variable,        ~statistic,
  "2m_temperature", "daily_minimum",
  "2m_temperature", "daily_maximum",
  "total_precipitation", "daily_sum"
)

# Period of analysis
start_date <- ymd("1970-01-01")
end_date <- ymd("2025-12-31")

# Late frost parameters
LATE_FROST_WARM_THRESHOLD <- 5 # in °C, minimum daily temperature for at least X consecutive days, after which a frost day is considered a late frost
LATE_FROST_WARM_MIN_DAYS  <- 6 # window of consecutive day with at least minimum daily temperature above the warm threshold
LATE_FROST_WINDOW_MONTHS  <- 3:6 # months during which a late frost can occur (for example, from March to June)

# Reference period:
# Must be sure that there are data files for climate normales on this period
# If not, generate the normales with script "02_WeatherNormals.R"
start_date_normals <- "1971"
end_date_normals <- "2000"

#===============================================================================
# 3) Load climatic normales data files  ------
#===============================================================================

# Find all prepared files
prepared_files <- list.files(here(dir$prepared))
# Filter to retain files with "normales" in their name
normals_files <- prepared_files[grepl("climate_normales", prepared_files)]
# Filter to retain files with reference period corresponding to the one specified
normals_ref_files <- normals_files[grepl(paste0(start_date_normals, "_", end_date_normals), normals_files)]

# Load temperature normals
temperature_normals_percentiles <- readRDS(
  here(
    dir$prepared, 
    normals_ref_files[grepl("percentiles", normals_ref_files)]
    )
  )
temperature_normals <- readRDS(
  here(
    dir$prepared, 
    normals_ref_files[grepl("temperature", normals_ref_files) 
                      & !(grepl("percentile", normals_ref_files)) 
                      & !(grepl("gs_temperature", normals_ref_files))]
    )
  )

# Add rolling percentiles for the 29th of feb to correspond to the mean between 28th of feb and 1st of march, as there are no percentiles for the 29th of feb (leap year day)
percentile_cols <- c("p0.01", "p0.05", "p0.10", "p0.25", "p0.50", "p0.75", "p0.90", "p0.95", "p0.99")

feb28_percentiles <- temperature_normals_percentiles %>%
  filter(month == 2, day == 28) %>%
  dplyr::select(x, y, variable, statistic, all_of(percentile_cols))

mar01_percentiles <- temperature_normals_percentiles %>%
  filter(month == 3, day == 1) %>%
  dplyr::select(x, y, variable, statistic, all_of(percentile_cols))

feb29_percentiles <- feb28_percentiles %>%
  left_join(mar01_percentiles,
            by = c("x", "y", "variable", "statistic"),
            suffix = c("_feb28", "_mar01")) %>%
  mutate(
    p0.01 = (p0.01_feb28 + p0.01_mar01) / 2,
    p0.05 = (p0.05_feb28 + p0.05_mar01) / 2,
    p0.10 = (p0.10_feb28 + p0.10_mar01) / 2,
    p0.25 = (p0.25_feb28 + p0.25_mar01) / 2,
    p0.50 = (p0.50_feb28 + p0.50_mar01) / 2,
    p0.75 = (p0.75_feb28 + p0.75_mar01) / 2,
    p0.90 = (p0.90_feb28 + p0.90_mar01) / 2,
    p0.95 = (p0.95_feb28 + p0.95_mar01) / 2,
    p0.99 = (p0.99_feb28 + p0.99_mar01) / 2
  ) %>%
  dplyr::select(x, y, variable, statistic, all_of(percentile_cols)) %>%
  mutate(month = 2L, 
         day = 29L, 
         reference_period = paste(start_date_normals, end_date_normals, sep = "_")
         )

temperature_normals_percentiles <- temperature_normals_percentiles %>%
  bind_rows(feb29_percentiles) %>%
  arrange(x, y, month, day)

# Load precipitation normals
precipitation_normals <- readRDS(
  here(
    dir$prepared, 
    normals_ref_files[grepl("precipitation", normals_ref_files) 
                      & !grepl("gs_precipitation", normals_ref_files)]
    )
  )

# Load growing season normals (saved by 02_WeatherNormals.R)
# - gs_temperature: one row per (x, y, statistic), columns gs_mar_oct_tmean, gs_apr_oct_tmean,
#   gs_etccdi_tmean, gs_etccdi_avg_start_doy, gs_etccdi_avg_end_doy, gs_etccdi_avg_days
# - gs_precipitation: one row per (x, y), columns gs_mar_oct_precip_total, gs_apr_oct_precip_total,
#   gs_etccdi_precip_total
gs_temperature_normals   <- readRDS(
  here(
    dir$prepared, 
    normals_ref_files[grepl("gs_temperature",   normals_ref_files)]
    )
  )
gs_precipitation_normals <- readRDS(
  here(
    dir$prepared, 
    normals_ref_files[grepl("gs_precipitation", normals_ref_files)]
    )
  )

# Add percentiles to precipitation df: the YEARLY wet-day percentiles of each
# cell (one row per x, y), used as the R90p/R95p/R99p thresholds at every
# frequency. Selected explicitly by freq -- the normals file also holds
# monthly/quarterly/weekly percentile rows, so taking the first row per cell
# (previous slice(1)) silently picked the January monthly ones.
precipitation_normals_percentiles <- precipitation_normals %>%
  filter(freq == "yearly") %>%
  dplyr::select(x, y, PREC0.90P, PREC0.95P, PREC0.99P)
stopifnot(!anyDuplicated(precipitation_normals_percentiles[, c("x", "y")]))

#===============================================================================
# One year at a time. Sections 2 to 5 below run once per year of the period
# (loop body not indented), so memory holds one year of daily data whatever
# the length of the period -- loading 1970-2025 at once needs several hundred
# GB. Every indicator is computed within a calendar year (spells are grouped by
# year, late frost is March-June, growing seasons are within the year) or
# within an ISO year for weekly rows, so the results are the same as a
# full-period run.
#
# Each year reads its own monthly files plus December of the previous year and
# January of the next one (within the period): ISO weeks of year `yr` can start
# on 29 Dec of yr-1 and end on 3 Jan of yr+1. Calendar aggregates keep
# `year == yr`, weekly aggregates keep `iso_year == yr`.
#
# Output: one folder per table in dir$prepared, one .rds per year, e.g.
#   weather_temperature_<y1>_<y2>_reference_<r1>_<r2>/2023.rds
# (read by 04_Spat_Aggreg.R one year at a time).
#===============================================================================

out_tag <- paste0(year(start_date), "_", year(end_date), "_reference_", start_date_normals, "_", end_date_normals)
out_dirs <- c(
  temperature          = here(dir$prepared, paste0("weather_temperature_", out_tag)),
  precipitation        = here(dir$prepared, paste0("weather_precipitation_", out_tag)),
  temperature_weekly   = here(dir$prepared, paste0("weather_temperature_weekly_", out_tag)),
  precipitation_weekly = here(dir$prepared, paste0("weather_precipitation_weekly_", out_tag))
)
for (d in out_dirs) {
  unlink(d, recursive = TRUE) # no stale years from an earlier run
  dir.create(d, recursive = TRUE)
}

objects_before_loop <- c(ls(), "objects_before_loop")
for (yr in year(start_date):year(end_date)) {

message("03: year ", yr)
read_start <- max(start_date, ymd(paste0(yr - 1, "-12-01")))
read_end   <- min(end_date,   ymd(paste0(yr + 1, "-01-31")))

#===============================================================================
# 2) Combine all ncdf files in a dataframe to get all daily observations
# in a single object and then compute monthly, quarterly and yearly aggregates
# for temperature and precipitation ------
#===============================================================================

# Loop for each row in params
weather_list <- params %>%
  # filter(variable %in% c("total_precipitation")) %>%
  mutate(
    output = map2(variable, statistic, ~{
      # 1) Process ERA5 files (this year + buffer months, see above)
      df_weather <- process_era5_files(
        source_dir = dir$source,
        variable = .x,
        statistic = .y,
        start_date = read_start,
        end_date = read_end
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
    temp_C = `2m_temperature_daily_maximum` - 273.15
  ) %>%
  dplyr::select(x, y, date, variable, statistic, file, temp_C)

# Derive a daily_mean substitute from sine-interpolation between Tmin/Tmax.
# ERA5-Land no longer provides a real daily_mean statistic (dropped
# 2026-09-04); mean_C_sine is a mathematically legitimate substitute -- the
# average of the sine term over each half-day is exactly zero, so the
# interpolated mean equals (tmin+tmax)/2 in the continuous limit -- see
# quality_reports/plans/eager-sprouting-deer.md. This also produces the
# sub-daily exposure-bin histogram (degree_day_exposure) used by the
# degree-day sections (4b, 4c-quinquies) below.
tmin_tmax_wide <- temperature_min_df %>%
  dplyr::select(x, y, date, tmin_C = temp_C) %>%
  inner_join(temperature_max_df %>% dplyr::select(x, y, date, tmax_C = temp_C), by = c("x", "y", "date"))

degree_day_exposure <- compute_degree_day_exposure_dt(
  df       = tmin_tmax_wide,
  tmin_col = "tmin_C",
  tmax_col = "tmax_C"
)
rm(tmin_tmax_wide); gc()

temperature_mean_df <- degree_day_exposure %>%
  dplyr::select(x, y, date, temp_C = mean_C_sine) %>%
  mutate(variable = "2m_temperature", statistic = "daily_mean", file = "derived_sine_interpolation") %>%
  dplyr::select(x, y, date, variable, statistic, file, temp_C)

# Merge all temperature statistics into one wide daily table
temperature_df <- temperature_mean_df %>%
  bind_rows(temperature_min_df, temperature_max_df) %>%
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
rm(weather_list, temperature_min_df, temperature_max_df, temperature_mean_df); gc()

# Add rolling percentiles to temperature df
temperature_df <- temperature_df %>%
  left_join(temperature_normals_percentiles, by = c("x", "y", "month", "day", "variable", "statistic")) 

precipitation_df <- precipitation_df %>%
  left_join(precipitation_normals_percentiles, by = c("x", "y"))

#===============================================================================
# 4) Create yearly, monthly and quarterly temperature data ------
#===============================================================================

df <- temperature_df
# Transform in data table
df <-  setDT(df)
# Calendar year yr only; the buffer days are kept in df_buffer for the weekly
# section (4f)
df_buffer <- df
df <- df_buffer[year == yr]

# Monthly stats
monthly <- df[
  ,
  .(
    min = min(temp_C, na.rm = TRUE),
    max = max(temp_C, na.rm = TRUE),
    mean = mean(temp_C, na.rm = TRUE),
    sd = sd(temp_C, na.rm = TRUE),
    # na.rm for a day with no percentile; NA when no day of the group has one
    # (daily_mean: 02 computes no daily_mean percentiles), not a false 0
    cold_days = if (all(is.na(p0.10))) NA_integer_ else sum(temp_C < p0.10, na.rm = TRUE),
    hot_days  = if (all(is.na(p0.90))) NA_integer_ else sum(temp_C > p0.90, na.rm = TRUE)
  ),
  by = .(x, y, year, month, statistic)
][, freq := "monthly"]

# Monthly stats
quarterly <- df[
  ,
  .(
    min = min(temp_C, na.rm = TRUE),
    max = max(temp_C, na.rm = TRUE),
    mean = mean(temp_C, na.rm = TRUE),
    sd = sd(temp_C, na.rm = TRUE),
    cold_days = if (all(is.na(p0.10))) NA_integer_ else sum(temp_C < p0.10, na.rm = TRUE), # see monthly
    hot_days  = if (all(is.na(p0.90))) NA_integer_ else sum(temp_C > p0.90, na.rm = TRUE)
  ),
  by = .(x, y, year, quarter, statistic)
][, freq := "quarterly"]

# Yearly stats
yearly <- df[
  ,
  .(
    min = min(temp_C, na.rm = TRUE),
    max = max(temp_C, na.rm = TRUE),
    mean = mean(temp_C, na.rm = TRUE),
    sd = sd(temp_C, na.rm = TRUE),
    cold_days = if (all(is.na(p0.10))) NA_integer_ else sum(temp_C < p0.10, na.rm = TRUE), # see monthly
    hot_days  = if (all(is.na(p0.90))) NA_integer_ else sum(temp_C > p0.90, na.rm = TRUE)
  ),
  by = .(x, y, year, statistic)
][, freq := "yearly"]


# Compute number of days within temperature bins
# Define bins: cut() returns factor, so force levels
bins <- c(-100, seq(0, 35, by = 1), Inf)
bin_labels <- c(
  "below_0",
  paste0(0:34, "_", 1:35),  # generates "0_1", "1_2", ..., "29_30"
  "above_35"
)

df[, temp_bin := cut(
  temp_C,
  breaks = bins,
  labels = bin_labels,
  right = FALSE, 
  include.lowest = TRUE
)]

# Helper: aggregate, pivot wider
bin_counts <- function(by_cols, freq_name) {
  # by_cols = "month"
  # freq_name = "monthly"
  tmp <- df[
    ,
    .(days = .N),
    by = c("x", "y", "year", "statistic", by_cols, "temp_bin")
  ]
  
  
  tmp2 <- dcast(tmp, ... ~ temp_bin, value.var = "days", fill = 0)
  # A bin with no day anywhere in this year (e.g. no day >= 35 C in a cool
  # year) has no column after dcast: add it as 0, as a full-period run gives
  missing_bins <- setdiff(bin_labels, names(tmp2))
  if (length(missing_bins) > 0L) tmp2[, (missing_bins) := 0L]
  tmp2[, freq := freq_name]
  
  setnames(tmp2, old = bin_labels, new = paste0("days_bin_", bin_labels))
  
  tmp2
}

bins_month <- bin_counts("month", "monthly")
bins_quarter <- bin_counts("quarter", "quarterly")
bins_year <- bin_counts("year", "yearly")

# Add bins data to monthly, quarterly and yearly data
monthly <- monthly %>%
  left_join(bins_month, by = c("x", "y", "year", "month", "freq", "statistic"))
quarterly <- quarterly %>%
  left_join(bins_quarter, by = c("x", "y", "year", "quarter", "freq", "statistic"))
yearly <- yearly %>% 
  left_join(bins_year, by = c("x", "y", "year", "freq", "statistic")) %>% 
  dplyr::select(- year.1)

#===============================================================================
# 4b) Degree Days (DD) -- sine-interpolation bin exposure (Ortiz-Bobea method)
#
# Definition:
#   DD_above_T = sum over bins k with midpoint > T of (midpoint_k - T) * hours_k / 24
#   computed from the sub-daily sine-interpolated temperature trajectory
#   (degree_day_exposure, built in section 2 above) rather than a single
#   daily value. See quality_reports/plans/eager-sprouting-deer.md.
#
#   Computed once from the interpolated trajectory, not per daily statistic --
#   the exposure-bin method already captures the diurnal tmin/tmax swing, so
#   there is a single DD series rather than one per statistic. Output columns
#   (dd_above00..35) are joined onto monthly/quarterly/yearly by
#   (x, y, year, [month|quarter]) only, broadcasting the same value across the
#   daily_mean/daily_minimum/daily_maximum statistic rows.
#===============================================================================

dd_thresholds <- 0:35
bin_cols <- grep("^bin_", names(degree_day_exposure), value = TRUE)
setDT(degree_day_exposure)
degree_day_exposure[, `:=`(year = year(date), month = month(date), quarter = quarter(date), doy = yday(date))]
# Calendar year yr only; buffer days kept for the weekly DD (4f)
dde_buffer <- degree_day_exposure
degree_day_exposure <- dde_buffer[year == yr]

dd_bins_monthly   <- degree_day_exposure[, lapply(.SD, sum), by = .(x, y, year, month),   .SDcols = bin_cols]
dd_bins_quarterly <- degree_day_exposure[, lapply(.SD, sum), by = .(x, y, year, quarter), .SDcols = bin_cols]
dd_bins_yearly    <- degree_day_exposure[, lapply(.SD, sum), by = .(x, y, year),          .SDcols = bin_cols]

dd_monthly   <- degree_days_from_bins_dt(dd_bins_monthly,   thresholds = dd_thresholds, by = c("x", "y", "year", "month"))
dd_quarterly <- degree_days_from_bins_dt(dd_bins_quarterly, thresholds = dd_thresholds, by = c("x", "y", "year", "quarter"))
dd_yearly    <- degree_days_from_bins_dt(dd_bins_yearly,    thresholds = dd_thresholds, by = c("x", "y", "year"))

# Join GDD to the aggregated temperature tables (broadcast across statistic rows -- see header note)
monthly   <- monthly   %>% left_join(dd_monthly,   by = c("x", "y", "year", "month"))
quarterly <- quarterly %>% left_join(dd_quarterly, by = c("x", "y", "year", "quarter"))
yearly    <- yearly    %>% left_join(dd_yearly,    by = c("x", "y", "year"))

#===============================================================================
# 4c) Growing Season Length (GSL) — yearly only
#
# Definition (ETCCDI index GSL):
#   The number of days between:
#     • the START of the first span of >= WARM_MIN_DAYS consecutive days with
#       daily mean temperature > 5°C, occurring after January 1st;
#     • the START of the first span of >= WARM_MIN_DAYS consecutive days with
#       daily mean temperature <= 5°C, occurring after July 1st.
#   If no closing cold spell is found before Dec 31, GSL = 365 (or 366) - START DATE.
#   If no opening warm spell is found, GSL = 0 (no growing season).
#
# Only computed for daily_mean temperature, at yearly frequency.
# See: https://www.int-res.com/journals/cr/articles/cr019193
#===============================================================================

# GSL is computed via the helper function defined in 00_Functions.R: compute_gsl_dt()
# See 00_Functions.R for the implementation details.
gsl_yearly <- compute_gsl_dt(
  df           = df,
  temp_col     = "temp_C",
  temp_stat      = "daily_mean",
  warm_threshold = 5,
  min_spell_days = 6
)

# Attach to yearly table. On the OUTPUT columns only, a season that started
# and never closed gets gsl_end_doy = last doy + 1 (= start + gsl_days), so
# gsl_days = gsl_end_doy - gsl_start_doy on every row and the spatial mean of
# gsl_end_doy is not taken over the closed seasons only. gsl_yearly itself
# keeps NA: the gs_etccdi windows below rely on it (NA end = to year end).
gsl_out <- copy(gsl_yearly)
open_season <- gsl_out[, which(!is.na(gsl_start_doy) & is.na(gsl_end_doy))]
if (length(open_season) > 0L) {
  end_fill <- gsl_out$gsl_start_doy[open_season] + gsl_out$gsl_days[open_season]
  set(gsl_out, i = open_season, j = "gsl_end_doy",
      value = if (is.integer(gsl_out$gsl_end_doy)) as.integer(end_fill) else as.numeric(end_fill))
}
yearly <- yearly %>%
  left_join(gsl_out, by = c("x", "y", "year"))
rm(gsl_out, open_season)

# ggplot(gsl_yearly, aes(x = x, y = y, fill = gsl_days)) +
#   geom_tile() +
#   scale_fill_viridis_c(
#     name   = "Growing Season\nLength (days)",
#     option = "D",
#     na.value = "grey80"
#   ) +
#   facet_wrap(~ year) +
#   coord_fixed() +          # preserves correct lon/lat aspect ratio
#   labs(
#     title = "Growing Season Length by Year",
#     x     = "Longitude",
#     y     = "Latitude"
#   ) +
#   theme_bw() +
#   theme(
#     legend.position  = "bottom",
#     legend.key.width = unit(2, "cm"),
#     strip.background = element_rect(fill = "grey95"),
#     panel.spacing    = unit(0.3, "cm")
#   )

#===============================================================================
# 4c-bis) Last day-of-year lookup (leap-year aware)
#
# Reused below by the growing-season degree-day (4c-quinquies) and growing-
# season mean-temperature (4c-quater) blocks, wherever a growing-season window
# with no closing cold spell needs to run to the end of the year.
#===============================================================================

last_doy_of_year <- df[,
                       .(last_doy = max(doy)),
                       by = .(x, y, year)]

#===============================================================================
# 4c-quater) Growing Season Mean Temperature — three definitions, yearly only
# For each cell x year, computes the mean temperature (for whichever statistic
# is in df: daily_mean, daily_minimum, daily_maximum) within three growing
# season windows:
#   gs_mar_oct : calendar window, March 1 - October 31 (leap-year aware)
#   gs_apr_oct : calendar window, April 1 - October 31 (leap-year aware)
#   gs_etccdi  : spell-based window from gsl_yearly (gsl_start_doy / gsl_end_doy),
#                already computed in section 4c above; NA gsl_end_doy means the
#                window runs to the last day of the year (same convention as GSDD)
#
# Output columns (yearly table): gs_mar_oct_tmean, gs_apr_oct_tmean, gs_etccdi_tmean
#===============================================================================

# Calendar windows: derive actual DOY of Mar-01 / Apr-01 / Oct-31 per year (leap-year aware)
gs_calendar_windows <- df[, .(
  gs_mar_oct_start_doy = yday(as.Date(paste0(year, "-03-01"))),
  gs_mar_oct_end_doy   = yday(as.Date(paste0(year, "-10-31"))),
  gs_apr_oct_start_doy = yday(as.Date(paste0(year, "-04-01"))),
  gs_apr_oct_end_doy   = yday(as.Date(paste0(year, "-10-31"))),
  gs_mar_aug_start_doy = yday(as.Date(paste0(year, "-03-01"))),
  gs_mar_aug_end_doy   = yday(as.Date(paste0(year, "-08-31"))),
  gs_apr_sep_start_doy = yday(as.Date(paste0(year, "-04-01"))),
  gs_apr_sep_end_doy   = yday(as.Date(paste0(year, "-09-30")))
), by = .(x, y, year)]

gs_calendar_windows <- unique(gs_calendar_windows, by = c("x", "y", "year"))

# Join calendar + ETCCDI windows onto the daily data (reuse last_doy_of_year + gsl_yearly from section 4c-bis)
df_gs_temp <- df %>%
  left_join(gs_calendar_windows, by = c("x", "y", "year")) %>%
  left_join(
    gsl_yearly %>% dplyr::select(x, y, year, gs_etccdi_start_doy = gsl_start_doy, gs_etccdi_end_doy = gsl_end_doy),
    by = c("x", "y", "year")
  ) %>%
  left_join(last_doy_of_year, by = c("x", "y", "year")) %>%
  mutate(gs_etccdi_end_doy = if_else(is.na(gs_etccdi_end_doy), last_doy, gs_etccdi_end_doy)) %>%
  setDT()

gs_mar_oct_tmean_yearly <- df_gs_temp[
  doy >= gs_mar_oct_start_doy & doy <= gs_mar_oct_end_doy,
  .(gs_mar_oct_tmean = mean(temp_C, na.rm = TRUE)),
  by = .(x, y, year, statistic)
  ]

gs_apr_oct_tmean_yearly <- df_gs_temp[
  doy >= gs_apr_oct_start_doy & doy <= gs_apr_oct_end_doy,
  .(gs_apr_oct_tmean = mean(temp_C, na.rm = TRUE)),
  by = .(x, y, year, statistic)
  ]

gs_mar_aug_tmean_yearly <- df_gs_temp[
  doy >= gs_mar_aug_start_doy & doy <= gs_mar_aug_end_doy,
  .(gs_mar_aug_tmean = mean(temp_C, na.rm = TRUE)),
  by = .(x, y, year, statistic)
  ]

gs_apr_sep_tmean_yearly <- df_gs_temp[
  doy >= gs_apr_sep_start_doy & doy <= gs_apr_sep_end_doy,
  .(gs_apr_sep_tmean = mean(temp_C, na.rm = TRUE)),
  by = .(x, y, year, statistic)
  ]

gs_etccdi_tmean_yearly <- df_gs_temp[
  !is.na(gs_etccdi_start_doy) & doy >= gs_etccdi_start_doy & doy <= gs_etccdi_end_doy,
  .(gs_etccdi_tmean = mean(temp_C, na.rm = TRUE)),
  by = .(x, y, year, statistic)
  ]

# Attach all five to yearly table
yearly <- yearly %>%
  left_join(gs_mar_oct_tmean_yearly, by = c("x", "y", "year", "statistic")) %>%
  left_join(gs_apr_oct_tmean_yearly, by = c("x", "y", "year", "statistic")) %>%
  left_join(gs_mar_aug_tmean_yearly, by = c("x", "y", "year", "statistic")) %>%
  left_join(gs_apr_sep_tmean_yearly, by = c("x", "y", "year", "statistic")) %>%
  left_join(gs_etccdi_tmean_yearly,  by = c("x", "y", "year", "statistic"))

#===============================================================================
# 4c-quinquies) Growing Season Degree Days (GSDD) — three definitions, yearly only
#
# Same sine-interpolation bin-exposure degree-days as section 4b, restricted
# to each of the three growing-season windows already computed above
# (gs_mar_oct / gs_apr_oct via gs_calendar_windows in 4c-quater; gs_etccdi via
# gsl_yearly in 4c). Replaces the previous ETCCDI-only gsdd_above* columns
# with all three window definitions, renamed gs_etccdi_dd_above* for naming
# consistency with the gs_*_tmean / gs_*_precip_total columns elsewhere in
# this script. See quality_reports/plans/eager-sprouting-deer.md.
#
# Output columns (yearly table): gs_mar_oct_dd_above00..35,
#   gs_apr_oct_dd_above00..35, gs_etccdi_dd_above00..35
#===============================================================================

df_gs_dd <- degree_day_exposure %>%
  left_join(gs_calendar_windows, by = c("x", "y", "year")) %>%
  left_join(
    gsl_yearly %>% dplyr::select(x, y, year, gs_etccdi_start_doy = gsl_start_doy, gs_etccdi_end_doy = gsl_end_doy),
    by = c("x", "y", "year")
  ) %>%
  left_join(last_doy_of_year, by = c("x", "y", "year")) %>%
  mutate(gs_etccdi_end_doy = if_else(is.na(gs_etccdi_end_doy), last_doy, gs_etccdi_end_doy)) %>%
  setDT()

# Sum bin-hours within a DOY window per cell-year, then run BOTH the DD
# threshold sweep and the days-above-threshold sweep (fraction-of-day, same
# bin architecture), prefixing columns for this window (mirrors the
# analogous helper in 02_WeatherNormals.R's degree-day normals block, but
# per-year rather than averaged across a reference period). Applied to all 5
# growing-season window definitions.
gs_dd_window <- function(data, start_col, end_col, require_start_notna, prefix) {
  d <- data
  if (require_start_notna) d <- d[!is.na(get(start_col))]
  d <- d[doy >= get(start_col) & doy <= get(end_col)]
  yearly_bins <- d[, lapply(.SD, sum), by = .(x, y, year), .SDcols = bin_cols]
  out_dd   <- degree_days_from_bins_dt(yearly_bins, thresholds = dd_thresholds, by = c("x", "y", "year"))
  out_days <- days_above_from_bins_dt(yearly_bins, thresholds = dd_thresholds, by = c("x", "y", "year"))
  out <- out_dd[out_days, on = .(x, y, year)]
  setnames(out, setdiff(names(out), c("x", "y", "year")), paste0(prefix, "_", setdiff(names(out), c("x", "y", "year"))))
  out
}

gs_mar_oct_dd_yearly <- gs_dd_window(df_gs_dd, "gs_mar_oct_start_doy", "gs_mar_oct_end_doy", FALSE, "gs_mar_oct")
gs_apr_oct_dd_yearly <- gs_dd_window(df_gs_dd, "gs_apr_oct_start_doy", "gs_apr_oct_end_doy", FALSE, "gs_apr_oct")
gs_mar_aug_dd_yearly <- gs_dd_window(df_gs_dd, "gs_mar_aug_start_doy", "gs_mar_aug_end_doy", FALSE, "gs_mar_aug")
gs_apr_sep_dd_yearly <- gs_dd_window(df_gs_dd, "gs_apr_sep_start_doy", "gs_apr_sep_end_doy", FALSE, "gs_apr_sep")
gs_etccdi_dd_yearly  <- gs_dd_window(df_gs_dd, "gs_etccdi_start_doy",  "gs_etccdi_end_doy",  TRUE,  "gs_etccdi")

yearly <- yearly %>%
  left_join(gs_mar_oct_dd_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_apr_oct_dd_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_mar_aug_dd_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_apr_sep_dd_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_etccdi_dd_yearly,  by = c("x", "y", "year")) %>%
  arrange(x, y, year, statistic)

#===============================================================================
# 4d) Late Frost Events
#
# Definition:
#   A late frost event is identified within the window LATE_FROST_WINDOW_MONTHS
#   (default: February–May) as follows:
#     1. A WARM SPELL is defined as >= LATE_FROST_WARM_MIN_DAYS consecutive days
#        with daily MINIMUM temperature > LATE_FROST_WARM_THRESHOLD (default 5°C).
#        This represents vegetation actively breaking dormancy.
#     2. A LATE FROST occurs when, immediately after such a warm spell ends
#        (i.e. the very next day within the window), at least one day has
#        daily MINIMUM temperature < 0°C.
#     3. Each warm-spell → frost transition is counted as one independent event.
#
# Rationale for using daily minimum temperature throughout:
#   Using tmin for both the warm spell and the frost criterion is internally
#   consistent and agronomically conservative: if tmin > 5°C, nights are warm
#   enough for sustained plant development; if tmin < 0°C, a radiative frost
#   that harms exposed plant tissue is occurring. No widely agreed-upon formal
#   index for "false spring" exists in the ETCCDI catalogue; this definition
#   follows the approach of Augspurger (2013, Ecology) and Marino et al. (2011,
#   Agricultural and Forest Meteorology) who define false spring events by a
#   warm period followed by a sub-zero minimum temperature.
#
# Output columns:
#   late_frost_n_events   : number of independent late frost events in the year
#   late_frost_any        : 1 if at least one event, 0 otherwise
#   late_frost_first_doy  : DOY of the first frost day following a warm spell
#   late_frost_last_doy   : DOY of the last such frost day
#
# Monthly / quarterly outputs:
#   late_frost_n_events : count of events whose frost day falls in that month/quarter
#
# Implementation: compute_late_frost_dt() defined in 00_Functions.R
#===============================================================================

late_frost_events <- compute_late_frost_dt(
  df                  = df,
  temp_value          = "daily_minimum",
  tmin_col            = "temp_C",          
  warm_threshold      = LATE_FROST_WARM_THRESHOLD,
  warm_min_days       = LATE_FROST_WARM_MIN_DAYS,
  window_months       = LATE_FROST_WINDOW_MONTHS
)

# Yearly aggregation of late frost
late_frost_yearly <- late_frost_events[
  ,
  .(
    late_frost_n_events  = .N,
    late_frost_any       = 1L,
    late_frost_first_doy = min(frost_doy),
    late_frost_last_doy  = max(frost_doy)
  ),
  by = .(x, y, year)
]

# Fill years with no events: anti-join then bind, setting counts to 0
years_cells <- unique(df[, .(x, y, year)])
late_frost_yearly <- merge(
  years_cells, late_frost_yearly,
  by = c("x", "y", "year"), all.x = TRUE
)
late_frost_yearly[is.na(late_frost_n_events), `:=`(
  late_frost_n_events  = 0L,
  late_frost_any       = 0L,
  late_frost_first_doy = NA_integer_,
  late_frost_last_doy  = NA_integer_
)]

# Monthly aggregation: count events whose frost DOY falls in each month
late_frost_monthly <- late_frost_events[
  ,
  .(
    late_frost_n_events  = .N,
    late_frost_any       = 1L,
    late_frost_first_doy = min(frost_doy),
    late_frost_last_doy  = max(frost_doy)
  ),
  by = .(x, y, year, month)
]
# Fill all cell × year × month combinations with 0 where no events occurred
months_cells <- unique(df[, .(x, y, year, month)])
late_frost_monthly <- merge(
  months_cells, late_frost_monthly,
  by = c("x", "y", "year", "month"), all.x = TRUE
)
late_frost_monthly[is.na(late_frost_n_events), `:=`(
  late_frost_n_events  = 0L,
  late_frost_any       = 0L,
  late_frost_first_doy = NA_integer_,
  late_frost_last_doy  = NA_integer_
)]

# Quarterly aggregation
late_frost_quarterly <- late_frost_events[
  , 
  .(   
  late_frost_n_events  = .N,
  late_frost_any       = 1L,
  late_frost_first_doy = min(frost_doy),
  late_frost_last_doy  = max(frost_doy)
  ),
  by = .(x, y, year, quarter)
]
quarters_cells <- unique(df[, .(x, y, year, quarter)])
late_frost_quarterly <- merge(
  quarters_cells, late_frost_quarterly,
  by = c("x", "y", "year", "quarter"), all.x = TRUE
)
late_frost_quarterly[is.na(late_frost_n_events), `:=`(
  late_frost_n_events  = 0L,
  late_frost_any       = 0L,
  late_frost_first_doy = NA_integer_,
  late_frost_last_doy  = NA_integer_
)]

# Rename to avoid collision before join (monthly and quarterly share the same col name)
setnames(late_frost_monthly,   "late_frost_n_events", "late_frost_n_events")
setnames(late_frost_quarterly, "late_frost_n_events", "late_frost_n_events")

# Join late frost into the temperature aggregation tables
monthly   <- monthly   %>% left_join(late_frost_monthly,   by = c("x", "y", "year", "month"))
quarterly <- quarterly %>% left_join(late_frost_quarterly, by = c("x", "y", "year", "quarter"))
yearly    <- yearly    %>% left_join(late_frost_yearly,    by = c("x", "y", "year"))

#===============================================================================
# 4e) Late Frost intensity index - yearly index onlys
#===============================================================================

late_frost_intensity_yearly <- compute_late_frost_intensity_dt(
  df             = df,
  temp_col       = "temp_C",
  stat_tmin      = "daily_minimum",
  stat_tmean     = "daily_mean",
  warm_threshold = LATE_FROST_WARM_THRESHOLD,
  warm_min_days  = LATE_FROST_WARM_MIN_DAYS,
  dd_threshold   = 5,
  frost_months   = 3:6
)

yearly <- yearly %>%
  left_join(late_frost_intensity_yearly, by = c("x", "y", "year"))


#===============================================================================
# Add climate normals to the temperature tables
#===============================================================================

# Add climate normals to the table:
temperature_normals_renamed <- temperature_normals %>%
  rename_with(
    ~ paste0("reference_", .),
    -c(x, y, freq, quarter, month, any_of("week"), reference_period, statistic, variable)
  )

# For monthly data
temperature_normals_monthly <- temperature_normals_renamed %>% 
  filter(freq == "monthly") %>% 
  dplyr::select(-quarter, -any_of("week"))
monthly_weather_df <- monthly %>% 
  left_join(temperature_normals_monthly, by = c("x", "y", "month", "freq", "statistic"))

# For quarterly data
temperature_normals_quarterly <- temperature_normals_renamed %>% 
  filter(freq == "quarterly") %>% 
  dplyr::select(-month, -any_of("week"))
quarterly_weather_df <- quarterly %>% 
  left_join(temperature_normals_quarterly, by = c("x", "y", "quarter", "freq", "statistic"))

# For yearly
temperature_normals_yearly <- temperature_normals_renamed %>% 
  filter(freq == "historical") %>% 
  mutate(freq = "yearly") %>% 
  dplyr::select(-c(quarter, month), -any_of("week"))
yearly_weather_df <- yearly %>%
  left_join(temperature_normals_yearly, by = c("x", "y", "freq", "statistic"))

# Add reference growing season temperature normals (one row per x, y, statistic;
# computed in 02_WeatherNormals.R via compute_growing_season_windows() +
# compute_temperature_normals_dt()). Joined on (x, y, statistic) only since this
# normals table has no freq/month/quarter dimension.
gs_temperature_normals_renamed <- gs_temperature_normals %>%
  rename_with(
    ~ paste0("reference_", .),
    -c(x, y, statistic, variable, reference_period)
  ) %>%
  dplyr::select(-c(variable, reference_period))

yearly_weather_df <- yearly_weather_df %>%
  left_join(gs_temperature_normals_renamed, by = c("x", "y", "statistic"))

# Combine results
temperature_df <- bind_rows(
  monthly_weather_df,
  quarterly_weather_df,
  yearly_weather_df
  ) %>%
  arrange(freq, year, quarter, month, x,y) %>%
  dplyr::select(x, y, year, month, quarter, freq, variable, statistic, reference_period, everything())

#===============================================================================
# 4f) Weekly temperature data (ISO 8601 weeks) ------
#
# Same variables as the monthly table -- stats, cold/hot days, days in
# temperature bins, degree days, late-frost event counts -- per ISO week
# (year = ISO YEAR on these rows, week = ISO week 1-53, week_start = Monday,
# matching iso_week_to_date() used for the weekly price data). Yearly-only
# variables (growing season, GSL, late-frost intensity) are not weekly.
# Incomplete weeks at the edges of the period are dropped (see
# add_iso_week_cols_dt() in 00_Functions.R).
#
# Kept in its own table and saved to its own file
# (weather_temperature_weekly_...rds) rather than bound into temperature_df:
# binding would give every weekly row the ~400 yearly-only growing-season
# columns as NA, which at the 1970-2025 scale is hundreds of GB.
#===============================================================================

add_iso_week_cols_dt(df_buffer)
df_week <- df_buffer[iso_year == yr & complete_week == TRUE]
rm(df_buffer)
df_week[, temp_bin := cut(
  temp_C,
  breaks = bins,
  labels = bin_labels,
  right = FALSE,
  include.lowest = TRUE
)]

weekly <- df_week[
  ,
  .(
    min = min(temp_C, na.rm = TRUE),
    max = max(temp_C, na.rm = TRUE),
    mean = mean(temp_C, na.rm = TRUE),
    sd = sd(temp_C, na.rm = TRUE),
    cold_days = if (all(is.na(p0.10))) NA_integer_ else sum(temp_C < p0.10, na.rm = TRUE), # see monthly
    hot_days  = if (all(is.na(p0.90))) NA_integer_ else sum(temp_C > p0.90, na.rm = TRUE)
  ),
  by = .(x, y, iso_year, week, week_start, statistic)
][, freq := "weekly"]

# Days in temperature bins (same bins as monthly; bins with no day in any week are added as 0)
bins_week <- df_week[, .(days = .N), by = .(x, y, iso_year, week, statistic, temp_bin)]
bins_week <- dcast(bins_week, ... ~ temp_bin, value.var = "days", fill = 0)
missing_bins <- setdiff(bin_labels, names(bins_week))
if (length(missing_bins) > 0L) bins_week[, (missing_bins) := 0]
setnames(bins_week, old = bin_labels, new = paste0("days_bin_", bin_labels))

# Degree days (sine-interpolation bin exposure, as in 4b)
add_iso_week_cols_dt(dde_buffer)
dd_bins_weekly <- dde_buffer[iso_year == yr & complete_week == TRUE, lapply(.SD, sum), by = .(x, y, iso_year, week), .SDcols = bin_cols]
rm(dde_buffer)
dd_weekly <- degree_days_from_bins_dt(dd_bins_weekly, thresholds = dd_thresholds, by = c("x", "y", "iso_year", "week"))

# Late frost events counted in the ISO week of their frost day (window months
# 3-6, so an event never straddles an ISO/calendar year boundary)
late_frost_events[, frost_date := as.Date(paste0(year, "-01-01")) + frost_doy - 1]
late_frost_events[, `:=`(iso_year = as.integer(isoyear(frost_date)), week = as.integer(isoweek(frost_date)))]
late_frost_weekly <- late_frost_events[
  ,
  .(
    late_frost_n_events  = .N,
    late_frost_any       = 1L,
    late_frost_first_doy = min(frost_doy),
    late_frost_last_doy  = max(frost_doy)
  ),
  by = .(x, y, iso_year, week)
]
weeks_cells <- unique(df_week[, .(x, y, iso_year, week)])
late_frost_weekly <- merge(
  weeks_cells, late_frost_weekly,
  by = c("x", "y", "iso_year", "week"), all.x = TRUE
)
late_frost_weekly[is.na(late_frost_n_events), `:=`(
  late_frost_n_events  = 0L,
  late_frost_any       = 0L,
  late_frost_first_doy = NA_integer_,
  late_frost_last_doy  = NA_integer_
)]

weekly <- weekly %>%
  left_join(bins_week, by = c("x", "y", "iso_year", "week", "statistic")) %>%
  left_join(dd_weekly, by = c("x", "y", "iso_year", "week")) %>%
  left_join(late_frost_weekly, by = c("x", "y", "iso_year", "week")) %>%
  rename(year = iso_year)

# Weekly temperature normals (by ISO week number)
temperature_normals_weekly <- temperature_normals_renamed %>%
  filter(freq == "weekly") %>%
  dplyr::select(-c(quarter, month))
weekly_temperature_df <- weekly %>%
  left_join(temperature_normals_weekly, by = c("x", "y", "week", "freq", "statistic")) %>%
  arrange(year, week, x, y) %>%
  dplyr::select(x, y, year, week, week_start, freq, variable, statistic, reference_period, everything())

rm(df_week, bins_week, dd_bins_weekly, dd_weekly, late_frost_weekly, weeks_cells); gc()

#===============================================================================
# 4) Create yearly, monthly and quarterly precipitation data ------
#===============================================================================

# Transform in data table
df_precipitation <-  setDT(precipitation_df)

# Create binary variable for dry days, wet days (PRCP >= 1mm), very wet (>= 10mm) and very very wet (>= 20mm) days -- precipitation is in mm (converted from m at download, see download_era5_land_precip_daily())
df_precipitation[, dry_day := ifelse(total_precipitation_daily_sum < 1, TRUE, FALSE)]
df_precipitation[, wet_day := ifelse(total_precipitation_daily_sum >= 1, TRUE, FALSE)]
df_precipitation[, wet10mm := total_precipitation_daily_sum >= 10]
df_precipitation[, wet20mm := total_precipitation_daily_sum >= 20]

# Compute number of consecutive dry days within temperature bins
# First arrange data by (x,y) and then date
setorder(df_precipitation, x, y, date)

# Run ID over the entire series for each cell
df_precipitation[, dry_run_id := rleid(x, y, dry_day)]
df_precipitation[, wet_run_id := rleid(x, y, wet_day)]

# Dry spell length within each cell by month, quarter and year
df_precipitation[
  , 
  dry_spell_in_month := seq_len(.N) * dry_day, 
  by = .(x, y, year, month, dry_run_id)
  ]
df_precipitation[
  , 
  dry_spell_in_quarter := seq_len(.N) * dry_day,
  by = .(x, y, year, quarter, dry_run_id)
  ]
df_precipitation[
  , 
  dry_spell_in_year := seq_len(.N) * dry_day,
  by = .(x, y, year, dry_run_id)
  ]

# Wet spell length within each cell by month, quarter and year
df_precipitation[
  ,
  wet_spell_in_month := seq_len(.N) * wet_day,
  by = .(x, y, year, month, dry_run_id)
  ]
df_precipitation[
  , 
  wet_spell_in_quarter := seq_len(.N) * wet_day, 
  by = .(x, y, year, quarter, dry_run_id)
  ]
df_precipitation[
  , 
  wet_spell_in_year := seq_len(.N) * wet_day,
  by = .(x, y, year, dry_run_id)
  ]

# Calendar year yr only; buffer days kept for the weekly section (4-ter)
df_precip_buffer <- df_precipitation
df_precipitation <- df_precip_buffer[year == yr]

# Monthly stats
monthly <- df_precipitation[
  ,
  .(
    wet_days = sum(wet_day, na.rm = TRUE),
    dry_days = sum(dry_day, na.rm = TRUE),
    total_precip_wet_days = sum(fifelse(wet_day, total_precipitation_daily_sum, 0), na.rm = TRUE),
    wet10mm_days = sum(wet10mm, na.rm = TRUE),
    wet20mm_days = sum(wet20mm, na.rm = TRUE),
    R90p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.90P], na.rm = TRUE),
    R95p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.95P], na.rm = TRUE),
    R99p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.99P], na.rm = TRUE),
    Max_CDD = max(dry_spell_in_month, na.rm = T),
    Max_CWD = max(wet_spell_in_month, na.rm = T)
  ),
  by = .(x, y, year, month)
][, freq := "monthly"]

# Monthly stats
quarterly <- df_precipitation[
  ,
  .(
    wet_days = sum(wet_day, na.rm = TRUE),
    dry_days = sum(dry_day, na.rm = TRUE),
    total_precip_wet_days = sum(fifelse(wet_day, total_precipitation_daily_sum, 0), na.rm = TRUE),
    wet10mm_days = sum(wet10mm, na.rm = TRUE),
    wet20mm_days = sum(wet20mm, na.rm = TRUE),
    R90p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.90P], na.rm = TRUE),
    R95p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.95P], na.rm = TRUE),
    R99p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.99P], na.rm = TRUE),
    Max_CDD = max(dry_spell_in_quarter, na.rm = T),
    Max_CWD = max(wet_spell_in_quarter, na.rm = T)
  ),
  by = .(x, y, year, quarter)
][, freq := "quarterly"]

# Yearly stats
yearly <- df_precipitation[
  ,
  .(
    wet_days = sum(wet_day, na.rm = TRUE),
    dry_days = sum(dry_day, na.rm = TRUE),
    total_precip_wet_days = sum(fifelse(wet_day, total_precipitation_daily_sum, 0), na.rm = TRUE),
    wet10mm_days = sum(wet10mm, na.rm = TRUE),
    wet20mm_days = sum(wet20mm, na.rm = TRUE),
    R90p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.90P], na.rm = TRUE),
    R95p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.95P], na.rm = TRUE),
    R99p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.99P], na.rm = TRUE),
    Max_CDD = max(dry_spell_in_year, na.rm = T),
    Max_CWD = max(wet_spell_in_year, na.rm = T)
  ),
  by = .(x, y, year)
][, freq := "yearly"]

#===============================================================================
# 4-bis) Growing Season Total Precipitation — three definitions, yearly only
#
# Same three windows as for temperature (section 4c-quater):
#   gs_mar_oct : calendar window, March 1 - October 31 (leap-year aware)
#   gs_apr_oct : calendar window, April 1 - October 31 (leap-year aware)
#   gs_etccdi  : spell-based window from gsl_yearly (computed in the temperature
#                section above, from daily_mean temperature)
#
# Output columns (yearly table): gs_mar_oct_precip_total, gs_apr_oct_precip_total,
#   gs_etccdi_precip_total
#===============================================================================

# Calendar windows for the precipitation years (recomputed here since df_precipitation
# may not perfectly overlap df's years in some edge cases; logic is identical to 4c-quater)
gs_calendar_windows_precip <- df_precipitation[, .(
  gs_mar_oct_start_doy = yday(as.Date(paste0(year, "-03-01"))),
  gs_mar_oct_end_doy   = yday(as.Date(paste0(year, "-10-31"))),
  gs_apr_oct_start_doy = yday(as.Date(paste0(year, "-04-01"))),
  gs_apr_oct_end_doy   = yday(as.Date(paste0(year, "-10-31"))),
  gs_mar_aug_start_doy = yday(as.Date(paste0(year, "-03-01"))),
  gs_mar_aug_end_doy   = yday(as.Date(paste0(year, "-08-31"))),
  gs_apr_sep_start_doy = yday(as.Date(paste0(year, "-04-01"))),
  gs_apr_sep_end_doy   = yday(as.Date(paste0(year, "-09-30")))
), by = .(x, y, year)]

gs_calendar_windows_precip <- unique(gs_calendar_windows_precip, by = c("x", "y", "year"))

# Join calendar + ETCCDI windows (gsl_yearly, from the temperature section) onto daily precipitation
df_gs_precip <- df_precipitation %>%
  left_join(gs_calendar_windows_precip, by = c("x", "y", "year")) %>%
  left_join(
    gsl_yearly %>% dplyr::select(x, y, year, gs_etccdi_start_doy = gsl_start_doy, gs_etccdi_end_doy = gsl_end_doy),
    by = c("x", "y", "year")
  ) %>%
  left_join(last_doy_of_year, by = c("x", "y", "year")) %>%
  mutate(gs_etccdi_end_doy = if_else(is.na(gs_etccdi_end_doy), last_doy, gs_etccdi_end_doy)) %>%
  setDT()

gs_mar_oct_precip_yearly <- df_gs_precip[
  doy >= gs_mar_oct_start_doy & doy <= gs_mar_oct_end_doy,
  .(gs_mar_oct_precip_total = sum(total_precipitation_daily_sum, na.rm = TRUE)),
  by = .(x, y, year)
]

gs_apr_oct_precip_yearly <- df_gs_precip[
  doy >= gs_apr_oct_start_doy & doy <= gs_apr_oct_end_doy,
  .(gs_apr_oct_precip_total = sum(total_precipitation_daily_sum, na.rm = TRUE)),
  by = .(x, y, year)
]

gs_mar_aug_precip_yearly <- df_gs_precip[
  doy >= gs_mar_aug_start_doy & doy <= gs_mar_aug_end_doy,
  .(gs_mar_aug_precip_total = sum(total_precipitation_daily_sum, na.rm = TRUE)),
  by = .(x, y, year)
]

gs_apr_sep_precip_yearly <- df_gs_precip[
  doy >= gs_apr_sep_start_doy & doy <= gs_apr_sep_end_doy,
  .(gs_apr_sep_precip_total = sum(total_precipitation_daily_sum, na.rm = TRUE)),
  by = .(x, y, year)
]

gs_etccdi_precip_yearly <- df_gs_precip[
  !is.na(gs_etccdi_start_doy) & doy >= gs_etccdi_start_doy & doy <= gs_etccdi_end_doy,
  .(gs_etccdi_precip_total = sum(total_precipitation_daily_sum, na.rm = TRUE)),
  by = .(x, y, year)
]

# Attach all five to yearly precipitation table
yearly <- yearly %>%
  left_join(gs_mar_oct_precip_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_apr_oct_precip_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_mar_aug_precip_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_apr_sep_precip_yearly, by = c("x", "y", "year")) %>%
  left_join(gs_etccdi_precip_yearly,  by = c("x", "y", "year"))

# Add precipitation normales to the table:
precipitation_normals_renamed <- precipitation_normals %>%
  rename_with(
    ~ paste0("reference_", .),
    -c(x, y, freq, quarter, month, any_of("week"), reference_period, period)
  )
# For monthly data
precipitation_normals_monthly <- precipitation_normals_renamed %>% 
  filter(freq == "monthly") %>% 
  dplyr::select(-quarter, -any_of("week"))
monthly_precipitation_df <- monthly %>% 
  left_join(precipitation_normals_monthly, by = c("x", "y", "month", "freq"))

# For quarterly data
precipitation_normals_quarterly <- precipitation_normals_renamed %>% 
  filter(freq == "quarterly") %>% 
  dplyr::select(-month, -any_of("week"))
quarterly_precipitation_df <- quarterly %>% 
  left_join(precipitation_normals_quarterly, by = c("x", "y", "quarter", "freq"))

# For yearly
precipitation_normals_yearly <- precipitation_normals_renamed %>% 
  filter(freq == "yearly") %>%   
  dplyr::select(-c(quarter, month), -any_of("week"))
yearly_precipitation_df <- yearly %>%
  left_join(precipitation_normals_yearly, by = c("x", "y", "freq"))

# Add reference growing season precipitation normals (one row per x, y; computed in
# 02_WeatherNormals.R via compute_growing_season_windows() + compute_precipitation_normals_dt()).
# Joined on (x, y) only since there is no statistic/freq/month/quarter dimension
# for this table (total_precipitation has a single statistic: daily_sum).
gs_precipitation_normals_renamed <- gs_precipitation_normals %>%
  rename_with(
    ~ paste0("reference_", .),
    -c(x, y, reference_period)
    ) %>%
  dplyr::select(-reference_period)
yearly_precipitation_df <- yearly_precipitation_df %>%
  left_join(gs_precipitation_normals_renamed, by = c("x", "y"))

# Combine results
precipitation_df <- bind_rows(
  monthly_precipitation_df,
  quarterly_precipitation_df,
  yearly_precipitation_df
) %>%
  mutate(
    variable = "total_precipitation",
    statistic = "daily_sum"
  ) %>% 
  arrange(freq, year, quarter, month, x,y) %>%
  dplyr::select(x, y, year, month, quarter, freq, variable, statistic, reference_period, everything())

#===============================================================================
# 4-ter) Weekly precipitation data (ISO 8601 weeks) ------
#
# Same variables as the monthly table, per ISO week (year = ISO year,
# week_start = Monday); complete weeks only. Saved to its own file, like the
# weekly temperature table (section 4f).
#===============================================================================

add_iso_week_cols_dt(df_precip_buffer)

# Dry / wet spell length within each cell by ISO week
df_precip_buffer[
  ,
  dry_spell_in_week := seq_len(.N) * dry_day,
  by = .(x, y, iso_year, week, dry_run_id)
  ]
df_precip_buffer[
  ,
  wet_spell_in_week := seq_len(.N) * wet_day,
  by = .(x, y, iso_year, week, wet_run_id)
  ]

weekly <- df_precip_buffer[
  iso_year == yr & complete_week == TRUE,
  .(
    wet_days = sum(wet_day, na.rm = TRUE),
    dry_days = sum(dry_day, na.rm = TRUE),
    total_precip_wet_days = sum(fifelse(wet_day, total_precipitation_daily_sum, 0), na.rm = TRUE),
    wet10mm_days = sum(wet10mm, na.rm = TRUE),
    wet20mm_days = sum(wet20mm, na.rm = TRUE),
    R90p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.90P], na.rm = TRUE),
    R95p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.95P], na.rm = TRUE),
    R99p =  sum(total_precipitation_daily_sum[total_precipitation_daily_sum > PREC0.99P], na.rm = TRUE),
    Max_CDD = max(dry_spell_in_week, na.rm = T),
    Max_CWD = max(wet_spell_in_week, na.rm = T)
  ),
  by = .(x, y, iso_year, week, week_start)
][, freq := "weekly"]
setnames(weekly, "iso_year", "year")

# Weekly precipitation normals (by ISO week number)
precipitation_normals_weekly <- precipitation_normals_renamed %>%
  filter(freq == "weekly") %>%
  dplyr::select(-c(quarter, month))
weekly_precipitation_df <- weekly %>%
  left_join(precipitation_normals_weekly, by = c("x", "y", "week", "freq")) %>%
  mutate(
    variable = "total_precipitation",
    statistic = "daily_sum"
  ) %>%
  arrange(year, week, x, y) %>%
  dplyr::select(x, y, year, week, week_start, freq, variable, statistic, reference_period, everything())


#===============================================================================
# 5) Save data ------
#===============================================================================

# One .rds per year in each table's folder (see the header of the year loop)
saveRDS(temperature_df,          file.path(out_dirs[["temperature"]],          paste0(yr, ".rds")))
saveRDS(precipitation_df,        file.path(out_dirs[["precipitation"]],        paste0(yr, ".rds")))
# Weekly tables (ISO 8601 weeks) -- separate tables, see sections 4f / 4-ter
saveRDS(weekly_temperature_df,   file.path(out_dirs[["temperature_weekly"]],   paste0(yr, ".rds")))
saveRDS(weekly_precipitation_df, file.path(out_dirs[["precipitation_weekly"]], paste0(yr, ".rds")))

# Free this year's tables before the next one
rm(list = setdiff(ls(), c(objects_before_loop, "yr"))); gc()

}
#===============================================================================
# ---- END of the loop over years ----------------------------------------------
#===============================================================================
