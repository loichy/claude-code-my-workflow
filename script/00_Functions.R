#===============================================================================
# Description: Functions to download and aggregate ERA5-LAND data
#===============================================================================

# Load packages
if (!require("pacman")) install.packages("pacman")
pacman::p_load(ecmwfr, tidyverse, dplyr, terra, maps, here, ncdf4, raster, climate, devtools, lubridate,
               sf, sp, rnaturalearth, Matrix, readr, zoo, gstat, FNN, tmap, ggplot2, data.table,
               exactextractr, arrow)

# List directories
# dir$root resolves via ERA5_PROJECT_ROOT if set (needed on any machine where here::here()
# cannot auto-detect the project root, e.g. a checkout with no .Rproj/.git/.here marker),
# otherwise via here::here()'s own project-root detection. Verified empirically 2026-09-03:
# here(dir$root, ...) respects an overridden dir$root rather than silently using its own root.
# This makes the script portable across machines (local PC and the remote server) without any
# hardcoded absolute path in the committed file.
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

#===============================================================================

# Download function over multiple months for source data
#
# Downloads from ERA5-Land (derived-era5-land-daily-statistics, ~9km grid) as of
# 2026-09-04 -- migrated from plain ERA5 (25km) for finer spatial resolution. This
# dataset accepts the same request keys as the ERA5 single-levels version, including
# `product_type`, verified against the live CDS API 2026-09-04 (see
# quality_reports/plans/ancient-fluttering-cray.md). It excludes accumulated
# variables (precipitation), so it only ever serves temperature statistics here --
# see download_era5_land_precip_daily() for total_precipitation.

download_era5_ecmwfr <- function(variable,
                                 start_date,
                                 end_date,
                                 statistic,
                                 area = c(52, -6, 41, 10),
                                 # frequency = "6_hourly",
                                 time_zone = "utc+02:00",
                                 dataset = "derived-era5-land-daily-statistics",
                                 product_type = "reanalysis",
                                 user = "ecmwfr",
                                 key,
                                 output_file = NULL,
                                 output_dir) {
  
  # 1). Set API key
  wf_set_key(key = key, user = user)
  
  # 2). Create subdirectory for the variable and statistic
  variable_dir <- file.path(output_dir, variable, statistic)
  if (!dir.exists(variable_dir)) {
    dir.create(variable_dir, recursive = TRUE)
  }
  
  # 3). Generate date groups by month
  dates <- seq(ymd(start_date), ymd(end_date), by = "day")
  date_df <- tibble(date = dates) |>
    mutate(year = format(date, "%Y"),
           month = format(date, "%m"),
           day = format(date, "%d")) |>
    group_by(year, month)
  
  downloaded_files <- c()
  
  # 4). Loop through each group
  for (grp in group_split(date_df)) {
    year <- unique(grp$year)
    month <- unique(grp$month)
    days <- grp$day
    
    # Monthly file name
    if (is.null(output_file)) {
      output_file_month <- paste0("era5_", variable, "_", year, "-", month, "_", statistic, ".nc")
    } else {
      output_file_month <- gsub("\\.nc$", paste0("_", year, "-", month, ".nc"), output_file)
    }
    
    # Construct API request
    request <- list(
      dataset_short_name = dataset,
      product_type = product_type,
      variable = variable,
      year = year,
      month = month,
      day = days,
      daily_statistic = statistic,
      time_zone = time_zone,
      # frequency = frequency,
      area = area,
      format = "netcdf",
      target = output_file_month
    )
    
    
    
    # Launch request with retry logic
    max_retries <- 5
    file_path <- NULL
    
    for (attempt in 1:max_retries) {
      tryCatch({
        file_path <- wf_request(
          request = request,
          transfer = TRUE,
          user = user,
          path = variable_dir
        )
        break  # success, exit retry loop
      }, error = function(e) {
        if (grepl("429|rate limit|internal server error", e$message, ignore.case = TRUE)) {
          wait_time <- 60 * attempt  # 60s, 120s, 180s...
          message("Server error on attempt ", attempt, "/", max_retries, 
                  ". Waiting ", wait_time, "s before retrying...")
          Sys.sleep(wait_time)
          if (attempt == max_retries) {
            message("Max retries reached for ", output_file_month, ". Skipping.")
          }
        } else {
          stop(e)  # unexpected error, stop immediately
        }
      })
    }
    
    # Skip if download ultimately failed
    if (is.null(file_path)) next
    
    # Fixed pause between successful requests
    Sys.sleep(45)
    
    downloaded_files <- c(downloaded_files, file_path)
  }
  
  return(invisible(downloaded_files))
}

#===============================================================================
# Write a daily-statistic NetCDF using the exact "valid_time" (days since a fixed
# epoch) encoding that extract_dates() below expects -- verified 2026-09-04 against
# a real derived-era5-land-daily-statistics file (its own valid_time units are
# "days since <first requested date>"; here a fixed 1970-01-01 origin is used
# instead since layers may span a month boundary). Used by
# download_era5_land_precip_daily() so its output is indistinguishable, to every
# downstream function in this file, from the daily-statistics temperature files.
#===============================================================================

write_era5_daily_stat_nc <- function(r, dates, out_file, varname, var_units, var_longname) {
  lons <- terra::xFromCol(r, 1:ncol(r))
  lats <- terra::yFromRow(r, 1:nrow(r))
  arr  <- terra::as.array(r)  # [row (lat, descending), col (lon), layer]

  dim_lon  <- ncdim_def("longitude", "degrees_east", lons)
  dim_lat  <- ncdim_def("latitude", "degrees_north", lats)
  dim_time <- ncdim_def("valid_time", "days since 1970-01-01", as.numeric(as.Date(dates)))

  var_def <- ncvar_def(varname, var_units, list(dim_lon, dim_lat, dim_time),
                        missval = NA, longname = var_longname, prec = "double")
  nc <- nc_create(out_file, list(var_def))
  ncvar_put(nc, var_def, aperm(arr, c(2, 1, 3)))  # -> [lon, lat, time]
  nc_close(nc)
}

#===============================================================================
# Download daily total precipitation from ERA5-Land.
#
# derived-era5-land-daily-statistics excludes accumulated variables entirely
# (confirmed 2026-09-04 via ECMWF's own documentation and the live CDS API), so
# precipitation must come from the raw hourly `reanalysis-era5-land` dataset.
#
# ERA5-Land's accumulations reset daily at 00 UTC: the value at CDS time/valid_time
# 00:00 on date X is the full 24h total accumulated during the PRECEDING calendar
# day (ECMWF Confluence "ERA5-Land: data documentation"). So requesting
# time="00:00" on date D+1 returns day D's complete daily total -- confirmed
# empirically against 5 Meteo-France stations 2026-09-04 (3 dry-day matches; the
# one wet-day case showed ERA5-Land underestimating a convective event, a known
# reanalysis limitation, not a request-logic error -- see
# quality_reports/session_logs/2026-09-04_era5-land-migration.md). Only this one
# shifted hourly timestep per day is requested, not all 24.
#
# CDS wraps a `reanalysis-era5-land` response in a .zip (containing one data_0.nc)
# even when data_format="netcdf" is requested -- confirmed 2026-09-04, handled
# below by unzipping before reading.
#
# Requested (year, month, day) values are shifted +1 day relative to the target
# days, so a target day at the end of a month is requested against the FIRST day
# of the NEXT month -- output files are grouped by the true (shifted-back) target
# month, not the requested month.
#===============================================================================

download_era5_land_precip_daily <- function(start_date,
                                            end_date,
                                            area = c(52, -6, 41, 10),
                                            dataset = "reanalysis-era5-land",
                                            variable = "total_precipitation",
                                            statistic = "daily_sum",
                                            user = "ecmwfr",
                                            key,
                                            output_dir) {

  wf_set_key(key = key, user = user)

  variable_dir <- file.path(output_dir, variable, statistic)
  if (!dir.exists(variable_dir)) dir.create(variable_dir, recursive = TRUE)

  target_dates <- seq(ymd(start_date), ymd(end_date), by = "day")

  date_df <- tibble(target_date = target_dates, request_date = target_dates + days(1)) |>
    mutate(target_year = format(target_date, "%Y"),
           target_month = format(target_date, "%m")) |>
    group_by(target_year, target_month)

  downloaded_files <- c()

  for (grp in group_split(date_df)) {

    yr <- unique(grp$target_year)
    mo <- unique(grp$target_month)
    output_file_month <- file.path(
      variable_dir, paste0("era5_", variable, "_", yr, "-", mo, "_", statistic, ".nc")
    )

    # Requests are grouped by the SHIFTED request date's own (year, month), which
    # differs from this target month only for the request covering the target
    # month's last day (that request lands in the next calendar month).
    req_grouped <- grp |>
      mutate(req_year = format(request_date, "%Y"), req_month = format(request_date, "%m")) |>
      group_by(req_year, req_month)

    raw_files <- c()

    for (req_grp in group_split(req_grouped)) {

      request <- list(
        dataset_short_name = dataset,
        variable = variable,
        year = unique(req_grp$req_year),
        month = unique(req_grp$req_month),
        day = format(req_grp$request_date, "%d"),
        time = "00:00",
        area = area,
        data_format = "netcdf",
        target = paste0("era5land_precip_raw_", unique(req_grp$req_year), "-",
                        unique(req_grp$req_month), "_for_", yr, "-", mo, ".zip")
      )

      max_retries <- 5
      file_path <- NULL

      for (attempt in 1:max_retries) {
        tryCatch({
          file_path <- wf_request(request = request, transfer = TRUE, user = user, path = variable_dir)
          break
        }, error = function(e) {
          if (grepl("429|rate limit|internal server error", e$message, ignore.case = TRUE)) {
            wait_time <- 60 * attempt
            message("Server error on attempt ", attempt, "/", max_retries,
                    ". Waiting ", wait_time, "s before retrying...")
            Sys.sleep(wait_time)
            if (attempt == max_retries) {
              message("Max retries reached for ", yr, "-", mo, " precip request. Skipping.")
            }
          } else {
            stop(e)
          }
        })
      }

      if (is.null(file_path)) next
      Sys.sleep(45)
      raw_files <- c(raw_files, file_path)
    }

    if (length(raw_files) == 0) next

    extracted_ncs <- unlist(lapply(raw_files, function(rf) {
      if (grepl("\\.zip$", rf)) {
        ex_dir <- tempfile("era5land_precip_")
        dir.create(ex_dir)
        unzip(rf, exdir = ex_dir)
        list.files(ex_dir, pattern = "\\.nc$", full.names = TRUE)
      } else {
        rf
      }
    }))

    r_all <- do.call(c, lapply(extracted_ncs, terra::rast))

    layer_dates  <- as.Date(terra::time(r_all))
    target_layer <- layer_dates - days(1)
    keep         <- target_layer %in% grp$target_date
    ord          <- order(target_layer[keep])

    r_month    <- r_all[[which(keep)[ord]]] * 1000  # m -> mm, confirmed 2026-09-04
    out_dates  <- target_layer[keep][ord]
    names(r_month) <- as.character(out_dates)

    write_era5_daily_stat_nc(
      r_month, as.character(out_dates), output_file_month,
      varname = "tp", var_units = "mm", var_longname = "Total precipitation"
    )

    downloaded_files <- c(downloaded_files, output_file_month)
  }

  return(invisible(downloaded_files))
}

#===============================================================================

# Helper function: extract dates from NetCDF file
extract_dates <- function(nc_file) {
  # nc_file <- temp_files[1]
  nc <- nc_open(nc_file)
  # Extract the time variable
  time_vals <- ncvar_get(nc, "valid_time")
  time_units_attr <- ncatt_get(nc, "valid_time", "units")
  
  # Extract origin safely
  if (is.list(time_units_attr)) {
    time_units <- time_units_attr$value
  } else {
    time_units <- time_units_attr
  }
  
  origin <- sub(".*since ", "", time_units)
  dates <- as.Date(time_vals, origin = origin)
  nc_close(nc)
  return(dates)
}  #Add france layers and cropped (removed it unfortunatey)

#===============================================================================

# Automation of downloaded data processing and border delimitation

process_era5_files <- function(source_dir, 
                               variable, 
                               statistic,
                               start_date,
                               end_date) {
  # source_dir <- dir$source
  # variable <- "2m_temperature"
  # statistic <- "daily_min"
  # start_date <- ymd("1970-01-01") # Reference period for weather normals
  # end_date <- ymd("2019-12-31")
  
  # Convert start_date and end_date to Date objects
  start_date <- ymd(start_date) # Reference period for weather normals
  end_date <- ymd(end_date)
  
  # 1). Find all .nc file for a given month 
  nc_files <- list.files(source_dir, pattern = "\\.nc$", full.names = TRUE, recursive = T)
  
  # Filter files by variable and statistic
  nc_files <- nc_files[grepl(paste0(variable, ".*", statistic), basename(nc_files))]
  
  # Filter files on the reference period
  nc_files <- nc_files %>%
    tibble(path = .) %>%
    mutate(
      # Extract YYYY-MM from filename
      date_str = str_extract(path, "\\d{4}-\\d{2}"),
      date = ymd(paste0(date_str, "-01"))
    )  %>%
    filter(date >= start_date & date <= end_date) %>%
    pull(path)  # Only return the filtered file paths
  
  # 2). Open France borders shapefile
  # Get France borders with sf package
  france <- rnaturalearth::ne_countries(scale = "medium", country = "France", returnclass = "sf")
  
  # Harmonize projection with ncdf files
  rast_ncdf <- terra::rast(nc_files[1])  # Load the first netCDF file to get the CRS
  france_proj <- st_transform(france, crs(rast_ncdf))
  
  
  # 3). Transform into data frame format for each file
  processed_list <- lapply(nc_files, function(nc_file) {
    # nc_file <- nc_files[1]
    
    # Load netCDF file
    rast_data <- terra::rast(nc_file)  # Load raster
    
    # Crop data using France borders
    cropped <- crop(rast_data, vect(france_proj))
    masked <- mask(cropped, vect(france_proj))
    
    # Get dates in the layers of the raster
    dates <- extract_dates(nc_file)
      
    # Optional: if number of layers in raster doesn't match dates, warn
    if (nlyr(rast_data) != length(dates)) {
      warning(paste("Mismatch in file:", nc_file))
    }
      
    # Truncate or repeat dates to match layers, just in case
    names(rast_data) <- as.character(dates[seq_len(min(length(dates), nlyr(rast_data)))])
    layer_names <- names(rast_data)

    # Crop data using France borders
    cropped <- crop(rast_data, vect(france_proj))
    masked <- mask(cropped, vect(france_proj))
    
    # Transform into data frame format
    df <- as.data.frame(masked, xy = TRUE, na.rm = TRUE)
    
    # Add treated filename
    df$file <- basename(nc_file)
    
    # Pivot data longer
    df <- df %>%
      pivot_longer(cols = -c(x, y, file), 
                   names_to = "date", 
                   values_to = paste(variable, statistic, sep = "_")) %>%
      mutate(date = as.Date(date))  # Convert valid_time to Date type
    
    return(df)
  })
  
  # 4). Return all dataframes
  return(processed_list)
  
}


#===============================================================================
# ISO 8601 week columns
#
# Purpose:
#   Adds the weekly time keys used everywhere in the pipeline (normals,
#   series, spatial aggregates), following ISO 8601 -- weeks run Monday to
#   Sunday, week 1 is the week containing 4 January, a year has 52 or 53
#   weeks, and the first/last days of a calendar year can belong to the
#   neighbouring ISO year:
#     iso_year      : lubridate::isoyear(date)
#     week          : lubridate::isoweek(date), 1-53
#     week_start    : the Monday of the week (same as
#                     iso_week_to_date(week, iso_year) used for the weekly
#                     price data, Reseau national des marches)
#     complete_week : TRUE when all 7 days of the week are present in df.
#                     Only weeks at the edges of the data period can be
#                     incomplete (e.g. 2020-W01 starts 2019-12-30); they are
#                     excluded from weekly aggregates, since day counts and
#                     degree days over a partial week would be biased down.
#
#   Completeness is computed from the distinct dates of df (the ERA5 grid has
#   the same date coverage in every cell), via a small date lookup joined on
#   date -- cheap even on tens of millions of daily rows.
#
# Arguments:
#   df       : data.frame/data.table with a Date column (modified in place)
#   date_col : name of the date column (default "date")
#
# Returns:
#   df (data.table) with the four columns added
#===============================================================================

add_iso_week_cols_dt <- function(df, date_col = "date") {

  setDT(df)

  lookup <- data.table(date = unique(df[[date_col]]))
  lookup[, `:=`(
    iso_year   = as.integer(isoyear(date)),
    week       = as.integer(isoweek(date)),
    week_start = as.Date(floor_date(date, unit = "week", week_start = 1))
  )]
  lookup[, complete_week := .N == 7L, by = .(iso_year, week)]
  setnames(lookup, "date", date_col)

  df[lookup, on = date_col, `:=`(
    iso_year      = i.iso_year,
    week          = i.week,
    week_start    = i.week_start,
    complete_week = i.complete_week
  )]

  invisible(df[])
}

#===============================================================================

# Creation of climate normals by cells
# Temperature:
compute_temperature_normals_dt <- function(
    df,
    value_col,
    rolling_window = 7,
    percentiles = c(0.01, 0.05, 0.10, 0.25, 0.50, 0.75, 0.90, 0.95, 0.99),
    gs_windows = NULL,  # data.table from compute_growing_season_windows(); NULL = skip
    already_celsius = FALSE # TRUE when value_col is in Celsius (mean_C_sine), no Kelvin conversion
) {
  
  # variable_val = "2m_temperature"
  # statistic_val = "daily_mean"
  # value_col <- paste(variable, statistic, sep = "_")
  # rolling_window <- 7
  # climate_normals_temperature <- climate_normals_temperature %>% 
  #   filter(variable == variable_val, statistic == statistic_val)
  # df <- climate_normals_temperature$output %>%
  #   do.call(rbind, .)
  # percentiles = c(0.01, 0.05, 0.10, 0.25, 0.50, 0.75, 0.90, 0.95, 0.99)
  
  # Convert to data.table in-place
  setDT(df)
  
  df[, `:=`(
    year = year(date),
    quarter = quarter(date),
    month = month(date),
    day = day(date),
    doy = yday(date),
    temp_C = if (already_celsius) get(value_col) else get(value_col) - 273.15
  )]
  
  # Lookup table for rolling window
  expand_doy_window <- function(target_doy, window = rolling_window) {
    ((target_doy + (-window:window) - 1) %% 365) + 1
  }
  
  # Day-of-year <-> (month, day) labels from a FIXED non-leap calendar, so the
  # 365 targets are always 1 Jan ... 31 Dec. (Previously taken from the first
  # year in df: with a leap first year, doy 60 became 29 Feb, every later
  # label shifted by one and 31 Dec had no percentile -- and 03_Time_Aggreg.R,
  # which adds its own 29 Feb percentile row, then duplicated 29 Feb.)
  days_df <- data.table(date = seq(as.Date("2001-01-01"), as.Date("2001-12-31"), by = "day"))
  days_df <- days_df[, .(month = month(date), day = day(date), doy = yday(date))]

  lookup <- data.table(target_doy = 1:365)[, .(window_doy = expand_doy_window(target_doy)), by = target_doy]
  lookup <- merge(lookup, days_df[, .(target_doy = doy, target_month = month, target_day = day)], by = "target_doy")
  lookup <- merge(lookup, days_df[, .(window_doy = doy, window_month = month, window_day = day)], by = "window_doy")

  # 29 Feb observations (leap years) enter every window that contains 28 Feb,
  # instead of matching no window and being silently left out. No year is
  # dropped; the 29 Feb target itself is added in 03_Time_Aggreg.R as the
  # average of the 28 Feb and 1 Mar percentiles.
  feb29_windows <- lookup[window_month == 2 & window_day == 28][, window_day := 29L]
  lookup <- rbind(lookup, feb29_windows)
  
  # Join in data.table
  df_long <- merge(
    df, lookup,
    by.x = c("month", "day"),
    by.y = c("window_month", "window_day"),
    allow.cartesian = TRUE
  ) 
  
  
  # Grouped percentiles
  rolling <- df_long[
    ,
    as.list(quantile(temp_C, probs = percentiles, na.rm = TRUE, type=1)),
    by = .(x, y, target_month, target_day)
  ]
  
  # Monthly stats
  monthly <- df[
    ,
    .(
      min = min(temp_C, na.rm = TRUE),
      max = max(temp_C, na.rm = TRUE),
      mean = mean(temp_C, na.rm = TRUE),
      sd = sd(temp_C, na.rm = TRUE)
    ),
    by = .(x, y, month)
  ][, freq := "monthly"]
  
  # Quarterly stats
  quarterly <- df[
    ,
    .(
      min = min(temp_C, na.rm = TRUE),
      max = max(temp_C, na.rm = TRUE),
      mean = mean(temp_C, na.rm = TRUE),
      sd = sd(temp_C, na.rm = TRUE)
    ),
    by = .(x, y, quarter)
  ][, freq := "quarterly"]

  # Weekly stats (ISO 8601 weeks, complete weeks only -- see add_iso_week_cols_dt()).
  # Added after the rolling percentiles so the 15x window join above does not
  # carry the extra week columns. Week 53 exists only in some years, so its
  # normal averages over the reference years that have one.
  add_iso_week_cols_dt(df)
  weekly <- df[
    complete_week == TRUE,
    .(
      min = min(temp_C, na.rm = TRUE),
      max = max(temp_C, na.rm = TRUE),
      mean = mean(temp_C, na.rm = TRUE),
      sd = sd(temp_C, na.rm = TRUE)
    ),
    by = .(x, y, week)
  ][, freq := "weekly"]

  # Historical stats
  historical <- df[
    ,
    .(
      min = min(temp_C, na.rm = TRUE),
      max = max(temp_C, na.rm = TRUE),
      mean = mean(temp_C, na.rm = TRUE),
      sd = sd(temp_C, na.rm = TRUE)
    ),
    by = .(x, y)
  ][, `:=`(freq = "historical")]
  
  # Compute number of days within temperature bins
  # Define bins: cut() returns factor, so force levels
  bins <- c(-100, seq(0, 30, by = 1), Inf)
  bin_labels <- c(
    "below_0",
    paste0(0:29, "_", 1:30),  # generates "0_1", "1_2", ..., "29_30"
    "above_30"
  )
  
  df[, temp_bin := cut(
    temp_C,
    breaks = bins,
    labels = bin_labels,
    right = FALSE, 
    include.lowest = TRUE
  )]
  
  # Helper: aggregate, pivot wider
  # year_col: the year the period belongs to -- "iso_year" for ISO weeks,
  # whose first/last days can fall in the neighbouring calendar year.
  # weekly_only: restrict to complete ISO weeks.
  bin_counts <- function(by_cols, freq_name, year_col = "year", weekly_only = FALSE) {
    # by_cols = "month"
    # freq_name = "monthly"
    tmp <- df[
      if (weekly_only) complete_week == TRUE else TRUE,
      .(days = .N),
      by = c("x", "y", year_col, by_cols, "temp_bin")
    ]

    # Now: average across years to get mean days per period-unit.
    # A year with 0 days in a bin has NO row in `tmp`, so a plain mean(days)
    # would average over the years where the bin occurred only (overstating
    # rare bins: 2 days in one year out of 30 gave 2 instead of 2/30). The
    # mean is therefore taken with those years counted as 0: sum of days over
    # all years / number of years in which this period exists for the cell
    # (n_years -- e.g. fewer for ISO week 53). Identical to filling the
    # missing year x bin combinations with 0 before averaging, without
    # materialising them.
    period_cols <- unique(c("x", "y", by_cols))
    n_years <- unique(tmp[, unique(c(period_cols, year_col)), with = FALSE])[
      , .(n_years = .N), by = period_cols]
    tmp2 <- tmp[
      ,
      .(sum_days = sum(days, na.rm = TRUE)),
      by = c("x", "y", by_cols, "temp_bin")
    ]
    tmp2 <- n_years[tmp2, on = period_cols]
    tmp2[, mean_days := sum_days / n_years]
    tmp2[, c("sum_days", "n_years") := NULL]
    
    tmp3 <- dcast(tmp2, ... ~ temp_bin, value.var = "mean_days", fill = 0)
    
    # Ensure all bin columns are present even if no observations fell in that bin
    missing_bins <- setdiff(bin_labels, names(tmp3))
    if (length(missing_bins) > 0L) {
      tmp3[, (missing_bins) := 0]
    }
    
    tmp3[, freq := freq_name] 
    
    setnames(tmp3, old = bin_labels, new = paste0("days_bin_", bin_labels))
    
    tmp3
  }
  
  bins_month <- bin_counts("month", "monthly")
  bins_quarter <- bin_counts("quarter", "quarterly")
  bins_week <- bin_counts("week", "weekly", year_col = "iso_year", weekly_only = TRUE)
  bins_year <- bin_counts("year", "yearly")
  bins_historical <- bins_year[, .(
    days_bin_below_0 = mean(days_bin_below_0),
    days_bin_0_1 = mean(days_bin_0_1),
    days_bin_1_2 = mean(days_bin_1_2),
    days_bin_2_3 = mean(days_bin_2_3),
    days_bin_3_4 = mean(days_bin_3_4),
    days_bin_4_5 = mean(days_bin_4_5),
    days_bin_5_6 = mean(days_bin_5_6),
    days_bin_6_7 = mean(days_bin_6_7),
    days_bin_7_8 = mean(days_bin_7_8),
    days_bin_8_9 = mean(days_bin_8_9),
    days_bin_9_10 = mean(days_bin_9_10),
    days_bin_10_11 = mean(days_bin_10_11),
    days_bin_11_12 = mean(days_bin_11_12),
    days_bin_12_13 = mean(days_bin_12_13),
    days_bin_13_14 = mean(days_bin_13_14),
    days_bin_14_15 = mean(days_bin_14_15),
    days_bin_15_16 = mean(days_bin_15_16),
    days_bin_16_17 = mean(days_bin_16_17),
    days_bin_17_18 = mean(days_bin_17_18),
    days_bin_18_19 = mean(days_bin_18_19),
    days_bin_19_20 = mean(days_bin_19_20),
    days_bin_20_21 = mean(days_bin_20_21),
    days_bin_21_22 = mean(days_bin_21_22),
    days_bin_22_23 = mean(days_bin_22_23),
    days_bin_23_24 = mean(days_bin_23_24),
    days_bin_24_25 = mean(days_bin_24_25),
    days_bin_25_26 = mean(days_bin_25_26),
    days_bin_26_27 = mean(days_bin_26_27),
    days_bin_27_28 = mean(days_bin_27_28),
    days_bin_28_29 = mean(days_bin_28_29),
    days_bin_29_30 = mean(days_bin_29_30),
    days_bin_above_30 = mean(days_bin_above_30)
  ), by = .(x, y)][, `:=`(freq = "historical")]
  
  # -------------- Cold / hot days --------------
  # Average number of days per period below the 10th / above the 90th
  # percentile of the calendar day, over the reference years: the normals of
  # cold_days / hot_days in 03_Time_Aggreg.R, with the same definition (strict
  # inequalities; 29 Feb = average of the 28 Feb and 1 Mar percentiles).
  # Skipped if 0.10 and 0.90 are not among the requested `percentiles`.
  has_extremes <- all(c("10%", "90%") %in% names(rolling))
  if (has_extremes) {
    thresholds <- rolling[, .(x, y, month = target_month, day = target_day, p10 = `10%`, p90 = `90%`)]
    feb29 <- thresholds[(month == 2 & day == 28) | (month == 3 & day == 1),
                        .(month = 2L, day = 29L, p10 = sum(p10) / 2, p90 = sum(p90) / 2),
                        by = .(x, y)]
    thresholds <- rbind(thresholds, feb29, use.names = TRUE)
    df[thresholds, on = .(x, y, month, day), `:=`(is_cold = temp_C < i.p10, is_hot = temp_C > i.p90)]

    # Count per year x period, then average over the years in which the period
    # exists. Years with no cold / hot day have a row with 0, so they count.
    # year_col / weekly_only: see bin_counts() above.
    extreme_counts <- function(by_cols, freq_name, year_col = "year", weekly_only = FALSE) {
      tmp <- df[
        if (weekly_only) complete_week == TRUE else TRUE,
        .(cold_days = sum(is_cold, na.rm = TRUE), hot_days = sum(is_hot, na.rm = TRUE)),
        by = c("x", "y", year_col, by_cols)
      ]
      tmp[, .(cold_days = mean(cold_days), hot_days = mean(hot_days)), by = c("x", "y", by_cols)][, freq := freq_name][]
    }
    combined_extremes <- rbindlist(list(
      extreme_counts("month", "monthly"),
      extreme_counts("quarter", "quarterly"),
      extreme_counts("week", "weekly", year_col = "iso_year", weekly_only = TRUE),
      extreme_counts(character(0), "historical")
    ), use.names = TRUE, fill = TRUE)
  }

  # -------------- Combine stats + bins + cold / hot days --------------
  combined <- rbindlist(list(monthly, quarterly, weekly, historical), use.names = TRUE, fill = TRUE)
  combined_bins <- rbindlist(list(bins_month, bins_quarter, bins_week, bins_historical), use.names = TRUE, fill = TRUE)

  final <- merge(combined, combined_bins, by = c("x", "y", "freq", "quarter", "month", "week"), all = TRUE)
  if (has_extremes) {
    final <- merge(final, combined_extremes, by = c("x", "y", "freq", "quarter", "month", "week"), all = TRUE)
  }
  
  
  # -------------- Growing season temperature normals --------------------------
  # Only computed when gs_windows is supplied (output of compute_growing_season_windows).
  # For each definition, we:
  #   (a) restrict daily data to the season DOY window for each cell × year,
  #   (b) compute the mean temperature for that cell × year,
  #   (c) average across reference years: one value per cell.
  
  # Calendar definitions (gs_mar_oct, gs_apr_oct) use fixed DOY bounds per year
  # (leap-year aware). The ETCCDI definition uses the cell × year-specific
  # gs_etccdi_start_doy / gs_etccdi_end_doy from the windows table.
  
  # Output: data.table `gs_temp_normals` with one row per (x, y), columns:
  #   gs_mar_oct_tmean, gs_apr_oct_tmean, gs_mar_aug_tmean, gs_apr_sep_tmean,
  #   gs_etccdi_tmean, gs_etccdi_avg_start_doy, gs_etccdi_avg_end_doy, gs_etccdi_avg_days

  gs_temp_normals <- NULL

  if (!is.null(gs_windows)) {

    setDT(gs_windows)

    # Join season windows onto the daily data (one row per day × season definition)
    df_gs <- df[gs_windows, on = .(x, y, year), nomatch = 0L]

    # gs_mar_oct: March 1 – October 31
    gs_mar_oct_temp <- df_gs[doy >= gs_mar_oct_start_doy & doy <= gs_mar_oct_end_doy,
                             .(gs_mar_oct_tmean_yr = mean(temp_C, na.rm = TRUE)),
                             by = .(x, y, year)
    ][, .(gs_mar_oct_tmean = mean(gs_mar_oct_tmean_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_apr_oct: April 1 – October 31
    gs_apr_oct_temp <- df_gs[doy >= gs_apr_oct_start_doy & doy <= gs_apr_oct_end_doy,
                             .(gs_apr_oct_tmean_yr = mean(temp_C, na.rm = TRUE)),
                             by = .(x, y, year)
    ][, .(gs_apr_oct_tmean = mean(gs_apr_oct_tmean_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_mar_aug: March 1 – August 31
    gs_mar_aug_temp <- df_gs[doy >= gs_mar_aug_start_doy & doy <= gs_mar_aug_end_doy,
                             .(gs_mar_aug_tmean_yr = mean(temp_C, na.rm = TRUE)),
                             by = .(x, y, year)
    ][, .(gs_mar_aug_tmean = mean(gs_mar_aug_tmean_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_apr_sep: April 1 – September 30
    gs_apr_sep_temp <- df_gs[doy >= gs_apr_sep_start_doy & doy <= gs_apr_sep_end_doy,
                             .(gs_apr_sep_tmean_yr = mean(temp_C, na.rm = TRUE)),
                             by = .(x, y, year)
    ][, .(gs_apr_sep_tmean = mean(gs_apr_sep_tmean_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_etccdi: spell-based window, NA start/end means no growing season that year
    # Years with NA start (no warm spell) are excluded from the mean; if end is NA
    # the window ran to year-end (gs_etccdi_days already reflects this in the windows table).
    df_gs_etccdi <- df_gs[
      !is.na(gs_etccdi_start_doy) &
        doy >= gs_etccdi_start_doy &
        (is.na(gs_etccdi_end_doy) | doy <= gs_etccdi_end_doy)
    ]
    
    gs_etccdi_temp <- df_gs_etccdi[,
                                   .(gs_etccdi_tmean_yr = mean(temp_C, na.rm = TRUE)),
                                   by = .(x, y, year)
    ][, .(gs_etccdi_tmean = mean(gs_etccdi_tmean_yr, na.rm = TRUE)), by = .(x, y)]
    
    # Average ETCCDI window dates across reference years. A season that started
    # and never closed counts with end = start + days (last doy + 1), the same
    # convention as gsl_end_doy in 03_Time_Aggreg.R; averaging the closed seasons
    # only would bias the end date early. gs_windows itself keeps NA (= window
    # runs to year end), which the window filters rely on.
    gs_etccdi_dates <- gs_windows[,
                                  .(
                                    gs_etccdi_avg_start_doy = round(mean(gs_etccdi_start_doy, na.rm = TRUE)),
                                    gs_etccdi_avg_end_doy   = round(mean(
                                      fifelse(!is.na(gs_etccdi_start_doy) & is.na(gs_etccdi_end_doy),
                                              as.numeric(gs_etccdi_start_doy + gs_etccdi_days),
                                              as.numeric(gs_etccdi_end_doy)),
                                      na.rm = TRUE)),
                                    gs_etccdi_avg_days      = round(mean(gs_etccdi_days,       na.rm = TRUE))
                                  ),
                                  by = .(x, y)
    ]
    
    # Combine all growing season temperature normals into one table
    gs_temp_normals <- gs_mar_oct_temp[gs_apr_oct_temp, on = .(x, y)]
    gs_temp_normals <- gs_temp_normals[gs_mar_aug_temp, on = .(x, y)]
    gs_temp_normals <- gs_temp_normals[gs_apr_sep_temp, on = .(x, y)]
    gs_temp_normals <- gs_temp_normals[gs_etccdi_temp,  on = .(x, y)]
    gs_temp_normals <- gs_temp_normals[gs_etccdi_dates, on = .(x, y)]
  }
  
  return(list(
    rolling         = rolling,
    normals         = final[],
    gs_temp_normals = gs_temp_normals   # NULL if gs_windows was not supplied
    
  ))
  
  
}

# Precipitations
compute_precipitation_normals_dt <- function(df, value_col,
                                             gs_windows = NULL   # data.table from compute_growing_season_windows(); NULL = skip
) {
  
  # variable <- "total_precipitation"
  # statistic <- "daily_sum"
  # value_col <- paste(variable, statistic, sep = "_")
  # df <- climate_normals_temperature$output %>%
  #   do.call(rbind, .)
  
  # Convert to data.table in-place
  setDT(df)
  
  df[, `:=`(
    year = year(date),
    quarter = quarter(date),
    month = month(date),
    day = day(date),
    doy = yday(date)
  )]
  add_iso_week_cols_dt(df)

  # Create binary variable for dry days, wet days (PRCP >= 1mm), very wet (>= 10mm) and very very wet (>= 20mm) days -- precipitation is in mm (converted from m at download, see download_era5_land_precip_daily())
  df[, dry_day := ifelse(get(value_col) < 1, TRUE, FALSE)]
  df[, wet_day := ifelse(get(value_col) >= 1, TRUE, FALSE)]
  df[, wet10mm := get(value_col) >= 10]
  df[, wet20mm := get(value_col) >= 20]
  
  # Compute precipitations quantile
  quantiles_monthly <- df[
    wet_day == TRUE,
    .(
      PREC0.90P = quantile(get(value_col), prob = 0.90, na.rm = TRUE),
      PREC0.95P = quantile(get(value_col), prob = 0.95, na.rm = TRUE),
      PREC0.99P = quantile(get(value_col), prob = 0.99, na.rm = TRUE)
    ),
    by = .(x, y, month)
  ]
  
  quantiles_quarterly <- df[
    wet_day == TRUE,
    .(
      PREC0.90P = quantile(get(value_col), prob = 0.90, na.rm = TRUE),
      PREC0.95P = quantile(get(value_col), prob = 0.95, na.rm = TRUE),
      PREC0.99P = quantile(get(value_col), prob = 0.99, na.rm = TRUE)
    ),
    by = .(x, y, quarter)
  ]

  quantiles_weekly <- df[
    wet_day == TRUE & complete_week == TRUE,
    .(
      PREC0.90P = quantile(get(value_col), prob = 0.90, na.rm = TRUE),
      PREC0.95P = quantile(get(value_col), prob = 0.95, na.rm = TRUE),
      PREC0.99P = quantile(get(value_col), prob = 0.99, na.rm = TRUE)
    ),
    by = .(x, y, week)
  ]

  quantiles_historical <- df[
    wet_day == TRUE,
    .(
      PREC0.90P = quantile(get(value_col), prob = 0.90, na.rm = TRUE),
      PREC0.95P = quantile(get(value_col), prob = 0.95, na.rm = TRUE),
      PREC0.99P = quantile(get(value_col), prob = 0.99, na.rm = TRUE)
    ),
    by = .(x, y)
  ]
  
  # Monthly stats
  by_year_month <- df[
    ,
    .(
      wet_days = sum(wet_day, na.rm = TRUE),
      dry_days = sum(dry_day, na.rm = TRUE),
      total_precip_wet_days = sum(fifelse(wet_day, get(value_col), 0), na.rm = TRUE),
      wet10mm_days = sum(wet10mm, na.rm = TRUE),
      wet20mm_days = sum(wet20mm, na.rm = TRUE)
    ),
    by = .(x, y, year, month)
  ]
  
  monthly <- by_year_month[
    ,
    .(
      avg_wet_days = mean(wet_days, na.rm = TRUE),
      avg_dry_days = mean(dry_days, na.rm = TRUE),
      avg_total_precip_wet_days = mean(total_precip_wet_days, na.rm = TRUE),
      avg_wet10mm_days = mean(wet10mm_days, na.rm = TRUE),
      avg_wet20mm_days = mean(wet20mm_days, na.rm = TRUE)
    ),
    by = .(x, y, month)
  ][, freq := "monthly"]
  
  # Quarterly stats
  by_year_quarter <- df[
    ,
    .(
      wet_days = sum(wet_day, na.rm = TRUE),
      dry_days = sum(dry_day, na.rm = TRUE),
      total_precip_wet_days = sum(fifelse(wet_day, get(value_col), 0), na.rm = TRUE),
      wet10mm_days = sum(wet10mm, na.rm = TRUE),
      wet20mm_days = sum(wet20mm, na.rm = TRUE)
    ),
    by = .(x, y, year, quarter)
  ]
  
  quarterly <- by_year_quarter[
    ,
    .(
      avg_wet_days = mean(wet_days, na.rm = TRUE),
      avg_dry_days = mean(dry_days, na.rm = TRUE),
      avg_total_precip_wet_days = mean(total_precip_wet_days, na.rm = TRUE),
      avg_wet10mm_days = mean(wet10mm_days, na.rm = TRUE),
      avg_wet20mm_days = mean(wet20mm_days, na.rm = TRUE)
    ),
    by = .(x, y, quarter)
  ][, freq := "quarterly"]

  # Weekly stats (ISO 8601 weeks, complete weeks only; per ISO year, then
  # averaged across reference years -- week 53 over the years that have one)
  by_year_week <- df[
    complete_week == TRUE,
    .(
      wet_days = sum(wet_day, na.rm = TRUE),
      dry_days = sum(dry_day, na.rm = TRUE),
      total_precip_wet_days = sum(fifelse(wet_day, get(value_col), 0), na.rm = TRUE),
      wet10mm_days = sum(wet10mm, na.rm = TRUE),
      wet20mm_days = sum(wet20mm, na.rm = TRUE)
    ),
    by = .(x, y, iso_year, week)
  ]

  weekly <- by_year_week[
    ,
    .(
      avg_wet_days = mean(wet_days, na.rm = TRUE),
      avg_dry_days = mean(dry_days, na.rm = TRUE),
      avg_total_precip_wet_days = mean(total_precip_wet_days, na.rm = TRUE),
      avg_wet10mm_days = mean(wet10mm_days, na.rm = TRUE),
      avg_wet20mm_days = mean(wet20mm_days, na.rm = TRUE)
    ),
    by = .(x, y, week)
  ][, freq := "weekly"]

  # Yearly stat
  by_year <- df[
    ,
    .(
      wet_days = sum(wet_day, na.rm = TRUE),
      dry_days = sum(dry_day, na.rm = TRUE),
      total_precip_wet_days = sum(fifelse(wet_day, get(value_col), 0), na.rm = TRUE),
      wet10mm_days = sum(wet10mm, na.rm = TRUE),
      wet20mm_days = sum(wet20mm, na.rm = TRUE)
    ),
    by = .(x, y, year)
  ]
  
  yearly <- by_year[
    ,
    .(
      avg_wet_days = mean(wet_days, na.rm = TRUE),
      avg_dry_days = mean(dry_days, na.rm = TRUE),
      avg_total_precip_wet_days = mean(total_precip_wet_days, na.rm = TRUE),
      avg_wet10mm_days = mean(wet10mm_days, na.rm = TRUE),
      avg_wet20mm_days = mean(wet20mm_days, na.rm = TRUE)
    ),
    by = .(x, y)
  ][, `:=`(freq = "yearly", period = 1)]
  
  
  # Merge quantiles
  monthly  <- merge(monthly,  quantiles_monthly,    by = c("x", "y", "month"),    all.x = TRUE)
  quarterly <- merge(quarterly, quantiles_quarterly, by = c("x", "y", "quarter"),  all.x = TRUE)
  weekly   <- merge(weekly,   quantiles_weekly,      by = c("x", "y", "week"),     all.x = TRUE)
  yearly   <- merge(yearly,   quantiles_historical,  by = c("x", "y"),             all.x = TRUE)

  # And combine
  combined <- rbindlist(list(monthly, quarterly, weekly, yearly), use.names = TRUE, fill = TRUE)
  
  # -------------- Growing season precipitation normals ------------------------
  # Only computed when gs_windows is supplied (output of compute_growing_season_windows).
  # For each definition, we:
  #   (a) restrict daily data to the season DOY window for each cell × year,
  #   (b) compute the total precipitation for that cell × year,
  #   (c) average across reference years → one value per cell.
  
  # Logic mirrors the temperature counterpart in compute_temperature_normals_dt.
  
  # Output: data.table `gs_precip_normals` with one row per (x, y), columns:
  #   gs_mar_oct_precip_total, gs_apr_oct_precip_total, gs_mar_aug_precip_total,
  #   gs_apr_sep_precip_total, gs_etccdi_precip_total

  gs_precip_normals <- NULL

  if (!is.null(gs_windows)) {

    setDT(gs_windows)

    # Join season windows onto the daily precipitation data
    df_gs <- df[gs_windows, on = .(x, y, year), nomatch = 0L]

    # gs_mar_oct: March 1 – October 31
    gs_mar_oct_precip <- df_gs[doy >= gs_mar_oct_start_doy & doy <= gs_mar_oct_end_doy,
                               .(gs_mar_oct_precip_total_yr = sum(get(value_col), na.rm = TRUE)),
                               by = .(x, y, year)
    ][, .(gs_mar_oct_precip_total = mean(gs_mar_oct_precip_total_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_apr_oct: April 1 – October 31
    gs_apr_oct_precip <- df_gs[doy >= gs_apr_oct_start_doy & doy <= gs_apr_oct_end_doy,
                               .(gs_apr_oct_precip_total_yr = sum(get(value_col), na.rm = TRUE)),
                               by = .(x, y, year)
    ][, .(gs_apr_oct_precip_total = mean(gs_apr_oct_precip_total_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_mar_aug: March 1 – August 31
    gs_mar_aug_precip <- df_gs[doy >= gs_mar_aug_start_doy & doy <= gs_mar_aug_end_doy,
                               .(gs_mar_aug_precip_total_yr = sum(get(value_col), na.rm = TRUE)),
                               by = .(x, y, year)
    ][, .(gs_mar_aug_precip_total = mean(gs_mar_aug_precip_total_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_apr_sep: April 1 – September 30
    gs_apr_sep_precip <- df_gs[doy >= gs_apr_sep_start_doy & doy <= gs_apr_sep_end_doy,
                               .(gs_apr_sep_precip_total_yr = sum(get(value_col), na.rm = TRUE)),
                               by = .(x, y, year)
    ][, .(gs_apr_sep_precip_total = mean(gs_apr_sep_precip_total_yr, na.rm = TRUE)), by = .(x, y)]

    # gs_etccdi: spell-based window; years with no warm spell (NA start) excluded
    df_gs_etccdi <- df_gs[
      !is.na(gs_etccdi_start_doy) &
        doy >= gs_etccdi_start_doy &
        (is.na(gs_etccdi_end_doy) | doy <= gs_etccdi_end_doy)
    ]
    
    gs_etccdi_precip <- df_gs_etccdi[,
                                     .(gs_etccdi_precip_total_yr = sum(get(value_col), na.rm = TRUE)),
                                     by = .(x, y, year)
    ][, .(gs_etccdi_precip_total = mean(gs_etccdi_precip_total_yr, na.rm = TRUE)), by = .(x, y)]
    
    # Combine all growing season precipitation normals into one table
    gs_precip_normals <- gs_mar_oct_precip[gs_apr_oct_precip, on = .(x, y)]
    gs_precip_normals <- gs_precip_normals[gs_mar_aug_precip, on = .(x, y)]
    gs_precip_normals <- gs_precip_normals[gs_apr_sep_precip, on = .(x, y)]
    gs_precip_normals <- gs_precip_normals[gs_etccdi_precip,  on = .(x, y)]

  }
  
  return(list(
    result            = combined[],
    gs_precip_normals = gs_precip_normals   # NULL if gs_windows was not supplied
  ))
}

#===============================================================================

# Spatial desagregation function at the communes level, and at the petites régions agricoles level

#===============================================================================
# Build spatial-aggregation weights for ONE spatial level.
#
# Purpose:
#   Replaces the pre-refactor pattern of hand-copying IDW (communes) and
#   area-weighted coverage-fraction (PRA, RA) logic once per level inside
#   spatial_agg_era5(). Called ONCE per level (not once per weather file --
#   the grid + polygon geometry never change within a call), returning a
#   common shape regardless of method:
#     unit_id, unit_label, x, y, weight   (weight normalised to sum to 1 per unit)
#
# Arguments:
#   rast_template : SpatRaster used only for its grid (CRS + cell centers)
#   dir_sf        : path to the shapefile folder (dir$sf)
#   unit_cfg      : one row of the `spatial_units` config table (level,
#                   shapefile, id_col, label_col, method)
#   overseas_drop : optional list(col=, values=) to exclude non-mainland
#                   polygons before computing weights (NULL = no filtering)
#   valid_cells   : data.frame/data.table(x, y) of grid cells that actually
#                   carry weather data (the raster template's full grid
#                   includes sea/masked cells that process_era5_files() drops
#                   -- e.g. 17,871 template cells vs. 6,561 with real data
#                   over France). Restricting to these BEFORE normalising
#                   weights (rather than after, as a downstream join would)
#                   is what keeps weights summing to 1 per unit -- without
#                   this, a coastal unit's 4 "nearest" IDW neighbors (or an
#                   area-weighted polygon's covered pixels) could include a
#                   data-less sea cell, silently understating the result once
#                   that cell drops out of the join with no data to replace
#                   it. NULL = no restriction (matches raw raster template).
#
# Returns:
#   data.table(unit_id, unit_label, x, y, weight)
#===============================================================================

build_spatial_weights_dt <- function(rast_template, dir_sf, unit_cfg, overseas_drop = NULL, valid_cells = NULL) {

  ref_crs   <- crs(rast_template)
  id_col    <- unit_cfg$id_col
  label_col <- unit_cfg$label_col
  has_label <- !is.na(label_col)

  shp <- st_read(here(dir_sf, unit_cfg$shapefile), quiet = TRUE)
  shp <- st_transform(shp, ref_crs)

  if (!is.null(overseas_drop)) {
    shp <- shp[!(shp[[overseas_drop$col]] %in% overseas_drop$values), ]
  }

  cell_xy <- as.data.frame(xyFromCell(rast_template, 1:ncell(rast_template))) %>%
    mutate(cell_id = row_number())
  if (!is.null(valid_cells)) {
    cell_xy <- cell_xy %>% semi_join(valid_cells, by = c("x", "y"))
  }

  if (unit_cfg$method == "idw") {

    # IDW from 4 nearest raster cell centers to each polygon centroid,
    # searched only among cells with actual weather data (see valid_cells
    # note above) so weights always sum to 1.
    centroids      <- st_centroid(shp)
    unit_id_vec    <- centroids[[id_col]]
    unit_label_vec <- if (has_label) centroids[[label_col]] else NA_character_

    rast_coords <- as.matrix(cell_xy[, c("x", "y")])
    unit_coords <- st_coordinates(centroids)

    k  <- 4
    nn <- get.knnx(rast_coords, unit_coords, k = k)
    nn_idx <- as.vector(t(nn$nn.index))

    weights <- data.frame(
      unit_id    = rep(unit_id_vec, each = k),
      unit_label = rep(unit_label_vec, each = k),
      x          = rast_coords[nn_idx, 1],
      y          = rast_coords[nn_idx, 2],
      distance   = as.vector(t(nn$nn.dist))
    ) %>%
      group_by(unit_id) %>%
      mutate(weight = (1 / distance) / sum(1 / distance)) %>%
      ungroup() %>%
      dplyr::select(unit_id, unit_label, x, y, weight)

  } else if (unit_cfg$method == "area_weighted") {

    # Area-weighted coverage-fraction intersection via exactextractr
    # (unchanged logic from the pre-refactor PRA/RA aggregation), restricted
    # to valid_cells (see note above) BEFORE the per-unit weight
    # normalisation so weights always sum to 1.
    rast_index <- rast_template[[1]]
    values(rast_index) <- 1:ncell(rast_index)
    names(rast_index) <- "cell_id"

    shp$.row <- seq_len(nrow(shp))

    pixel_weights <- exact_extract(
      rast_index, shp, fun = NULL, include_cols = ".row"
    ) %>%
      bind_rows() %>%
      rename(cell_id = value) %>%
      filter(!is.na(cell_id)) %>%       # drop pixels fully outside France
      left_join(cell_xy, by = "cell_id") %>%
      filter(!is.na(x)) %>%             # drop pixels with no actual weather data
      group_by(.row) %>%
      mutate(weight = coverage_fraction / sum(coverage_fraction)) %>%
      ungroup()

    shp_attrs <- st_drop_geometry(shp)
    shp_attrs$unit_id    <- shp_attrs[[id_col]]
    shp_attrs$unit_label <- if (has_label) shp_attrs[[label_col]] else NA_character_
    shp_attrs <- shp_attrs[, c(".row", "unit_id", "unit_label")]

    weights <- pixel_weights %>%
      left_join(shp_attrs, by = ".row") %>%
      dplyr::select(unit_id, unit_label, x, y, weight)

  } else {
    stop("Unknown spatial aggregation method: ", unit_cfg$method)
  }

  as.data.table(weights)
}

#===============================================================================
# Store weather values as 4-byte floats (float32) in Parquet
#
# Purpose:
#   Halves the size of the measured values on disk. float32 keeps ~7
#   significant digits: relative error <= 6e-8 whatever the magnitude
#   (measured on the 2023 outputs: <= 2e-6 degC on temperatures, <= 3e-5 on
#   degree days up to ~850, <= 2e-5 mm on monthly totals up to ~440 mm), far
#   below ERA5-Land's own accuracy. Day/event counts are stored exactly.
#   Only the listed double columns are cast -- identifiers, years, months,
#   weeks and dates keep their type. Read back in R they come out as doubles
#   carrying the float32 value (e.g. 13.4 -> 13.3999996).
#
# Arguments:
#   dt   : data.table / data.frame to write
#   cols : value columns to cast (non-double columns are left unchanged)
#
# Returns:
#   an arrow Table, to pass to write_dataset() / write_parquet()
#===============================================================================

as_float32_table <- function(dt, cols) {
  tab <- arrow_table(dt)
  sch <- tab$schema
  for (n in intersect(cols, names(dt))) {
    if (is.double(dt[[n]])) sch[[n]] <- field(n, float32())
  }
  tab$cast(sch)
}

#===============================================================================
# NA-aware weighted mean, used per unit x column by spatial_agg_era5().
#
# Purpose:
#   Weighted mean of the cells with a value, weights renormalised over those
#   cells; NA when every cell is NA. When no cell is NA the weights already
#   sum to 1 (build_spatial_weights_dt()), so the plain weighted sum is
#   returned -- bit-identical to the previous sum(z * weight, na.rm = TRUE).
#
# Arguments:
#   z : numeric vector of cell values for one unit
#   w : numeric vector of the matching weights (sum to 1 over the unit)
#
# Returns:
#   a double of length 1
#===============================================================================

weighted_mean_na <- function(z, w) {
  ok <- !is.na(z)
  if (all(ok)) return(sum(z * w))
  if (!any(ok)) return(NA_real_)
  sum(z[ok] * w[ok]) / sum(w[ok])
}

#===============================================================================
# Spatial aggregation of prepared weather data to ONE spatial level at a time.
#
# Purpose:
#   For a given `spatial_level` (a row in the `spatial_units` config table --
#   see 04_Spat_Aggreg.R), builds the spatial weights once via
#   build_spatial_weights_dt(), then loops over the matching weather tables
#   written by 03_Time_Aggreg.R (one folder per table, one .rds per year,
#   read one year at a time) doing the same weighted-sum groupby regardless of aggregation
#   method, saving one Parquet dataset per variable x level x frequency to
#   dir$final, partitioned by year:
#     era5_<temperature|precipitation>_<level>_<freq>_<period>_reference_<ref>/year=YYYY/part-0.parquet
#   (freq = yearly / quarterly / monthly from the main 03 files, weekly from
#   the weather_*_weekly_* files; read back with arrow::open_dataset()).
#   Called once per row of `spatial_units` (04_Spat_Aggreg.R loops over levels).
#
# Arguments:
#   source_dir            : dir$prepared
#   start_year/end_year   : analysis period tag (matches 03_Time_Aggreg.R's
#                           saved filenames)
#   start_reference_year/end_reference_year : reference period tag
#   spatial_level         : one `level` value from `spatial_units`
#   spatial_units         : the config table (level, shapefile, id_col,
#                           label_col, method)
#===============================================================================

spatial_agg_era5 <- function(
    source_dir,
    start_year,
    end_year,
    start_reference_year,
    end_reference_year,
    spatial_level,
    spatial_units
    ){

  unit_cfg <- spatial_units[spatial_units$level == spatial_level, ]
  if (nrow(unit_cfg) != 1) stop("spatial_level '", spatial_level, "' not found (or not unique) in spatial_units")

  # Overseas exclusion filters -- reproduces the pre-refactor PRA/RA drop
  # lists exactly (communes and codes_postaux have none: codes_postaux's
  # source shapefile is mainland-France-only already).
  overseas_drops <- list(
    pra = list(col = "code_insee", values = c("971", "972", "973", "974", "976")),
    ra  = list(col = "name_insee", values = c("Guadeloupe", "Guyane", "Martinique", "La Réunion", "Mayotte"))
  )
  overseas_drop <- overseas_drops[[spatial_level]]

  # 1). Find the weather tables written by 03_Time_Aggreg.R for these periods:
  # one folder per table, one .rds per year
  # (weather_<temperature|precipitation>[_weekly]_<period>_reference_<ref>/YYYY.rds)
  period_tag <- paste0(start_year, "_", end_year, "_reference_", start_reference_year, "_", end_reference_year)
  dirs <- list.dirs(source_dir, full.names = TRUE, recursive = FALSE)
  ref_period_weather_dirs <- dirs[grepl(paste0("^weather_[a-z]+_(weekly_)?", period_tag, "$"), basename(dirs))]

  if (length(ref_period_weather_dirs) == 0L) stop("No weather folders found for spatial_level '", spatial_level, "' matching the requested periods")

  # 2). Load an ERA5 raster file to get the grid (CRS + cell centers)
  original_rasters <- list.files(
    here(dir$source),
    full.names = TRUE,
    recursive = TRUE,
    pattern = "\\.nc$"
    )
  rast_template <- rast(original_rasters[1])

  # 2b). Cells that actually carry weather data (the raster template's full
  # grid includes sea/masked cells process_era5_files() drops -- see
  # build_spatial_weights_dt()'s valid_cells doc). Read from the first
  # matching file only; assumes a consistent cell universe across weather
  # files for this call, which the pre-refactor PRA/RA code already assumed
  # by precomputing pixel weights once outside the per-file loop.
  first_df <- readRDS(list.files(ref_period_weather_dirs[1], pattern = "^[0-9]{4}\\.rds$", full.names = TRUE)[1])
  valid_cells <- unique(as.data.table(first_df)[, .(x, y)])
  rm(first_df); gc()

  # 3). Build this level's spatial weights ONCE -- geometry doesn't change
  # across weather files, unlike the pre-refactor code which recomputed
  # commune IDW weights inside the per-file loop.
  weights <- build_spatial_weights_dt(rast_template, dir$sf, unit_cfg, overseas_drop, valid_cells)

  # -----------------------------------------------------------------------
  # 4). Loop over weather files, aggregate to this spatial level
  # -----------------------------------------------------------------------

  grouping_vars_all <- c("unit_id", "unit_label", "year", "month", "quarter", "week", "week_start",
                         "freq", "variable", "statistic", "reference_period")

  out_dir_for <- function(var_label, fr) here(dir$final, paste0(
    "era5_", var_label, "_", spatial_level, "_", fr, "_",
    start_year, "_", end_year,
    "_reference_", start_reference_year, "_", end_reference_year
  ))

  for (wdir in ref_period_weather_dirs) {

    print(paste("Processing table:", wdir, "-- level:", spatial_level))

    # Output label from the SOURCE table name (weather_temperature_* /
    # weather_temperature_weekly_* -> "temperature"), not from the first row's
    # variable/statistic: one temperature table bundles all three statistics.
    var_label <- sub("^weather_([a-z]+)_.*$", "\\1", basename(wdir))
    year_files <- sort(list.files(wdir, pattern = "^[0-9]{4}\\.rds$", full.names = TRUE))

    # Pass 1 (reads each year, keeps only column names): per frequency, the
    # value columns to aggregate, decided over ALL years so that every year
    # partition of an output has the same columns. Value columns that are
    # entirely NA at a frequency over the whole period are dropped (e.g. the
    # yearly-only growing-season columns on monthly rows): they would only
    # come out as all-NA columns in the output.
    freq_cols <- list()
    for (f in year_files) {
      d <- readRDS(f)
      setDT(d)
      for (fr in unique(d$freq)) {
        d_fr <- d[freq == fr]
        grouping_vars <- intersect(grouping_vars_all, c("unit_id", "unit_label", names(d_fr)))
        key_cols <- intersect(c("x", "y", "reference_id", "period", grouping_vars), names(d_fr))
        weather_vars <- setdiff(names(d_fr), key_cols)
        # Safety net: drop any stray non-numeric metadata column not covered by
        # key_cols above, rather than crashing on `z * weight` -- found the hard
        # way when a leftover character "reference_id" column (excluded by the
        # pre-refactor code's non_weather_vars list, missed on the first pass of
        # this rewrite) reached this point.
        weather_vars <- weather_vars[sapply(d_fr[, ..weather_vars], is.numeric)]
        has_value <- weather_vars[sapply(d_fr[, ..weather_vars], function(z) any(!is.na(z)))]
        if (is.null(freq_cols[[fr]])) {
          freq_cols[[fr]] <- list(grouping_vars = grouping_vars, key_cols = key_cols,
                                  all_vars = weather_vars, has_value = has_value)
        } else {
          if (!setequal(freq_cols[[fr]]$all_vars, weather_vars) || !setequal(freq_cols[[fr]]$key_cols, key_cols)) {
            stop("spatial_agg_era5: columns differ between years in ", basename(wdir), " (", basename(f), ", ", fr, ")")
          }
          freq_cols[[fr]]$has_value <- union(freq_cols[[fr]]$has_value, has_value)
        }
        rm(d_fr)
      }
      rm(d)
      gc()
    }
    for (fr in names(freq_cols)) unlink(out_dir_for(var_label, fr), recursive = TRUE) # no stale year partitions from an earlier run

    # Pass 2: one year file at a time, one frequency at a time within it, so
    # peak memory is bounded by a single year of a single frequency whatever
    # the period length (weekly x communes over 1970-2025 is ~300M rows).
    for (f in year_files) {

      df <- readRDS(f)
      setDT(df)

      for (fr in unique(df$freq)) {

        grouping_vars <- freq_cols[[fr]]$grouping_vars
        key_cols      <- freq_cols[[fr]]$key_cols
        weather_vars  <- intersect(freq_cols[[fr]]$all_vars, freq_cols[[fr]]$has_value) # first year's column order
        out_dir <- out_dir_for(var_label, fr)

        df_yr <- df[freq == fr]

        # Join weights to weather data on (x, y); allow.cartesian since a given
        # cell can belong to (IDW: be a neighbor of) or overlap (area-weighted)
        # more than one spatial unit. nomatch = 0L drops cells with no covering
        # unit -- equivalent to the pre-refactor filter(!is.na(year)) step.
        #
        # Done in COLUMN CHUNKS rather than one shot: for communes (34,955 units,
        # k=4 IDW neighbors over ~6,561 cells), each cell is replicated ~21x by
        # the join, and a wide weather table (500+ columns for the full
        # 1980-2024 temperature series) multiplied by that replication factor
        # exceeds even a raised vector memory limit (hit in practice: "vector
        # memory limit of 512.0 Gb reached" on the full temperature file --
        # ~15M rows x 507 cols x ~21x replication is on the order of 1+ TB
        # materialized at once). Chunking columns keeps the cartesian-expanded
        # intermediate narrow, at the cost of re-running the (cheap) join once
        # per chunk; the result is numerically identical to a single-shot join.
        chunk_size  <- 20
        var_chunks  <- split(weather_vars, ceiling(seq_along(weather_vars) / chunk_size))

        # Chunks are column-bound as they come instead of kept in a list and
        # merged at the end (Reduce(merge) held every chunk plus each merge's
        # sorted copy -- the low-memory stop on communes x weekly, 2026-11-03).
        # Every chunk joins the same rows of df_yr to the same weights and
        # groups by the same keys, so groups come out in the same order; this
        # is asserted below rather than assumed.
        result <- NULL
        for (vars in var_chunks) {
          sub_df   <- df_yr[, c(key_cols, vars), with = FALSE]
          weighted <- weights[sub_df, on = .(x, y), allow.cartesian = TRUE, nomatch = 0L]
          # NA-aware weighted mean: weights are renormalised over the cells
          # with a value, and a unit whose cells are all NA stays NA. Weights
          # sum to 1 per unit, so columns without NA are unchanged; the old
          # sum(z * weight, na.rm = TRUE) counted NA cells as 0 (e.g. "no
          # late-frost event" doy came out as 0 or pulled towards 0).
          out <- weighted[,
                          lapply(.SD, weighted_mean_na, w = weight),
                          by = grouping_vars,
                          .SDcols = vars
          ]
          rm(sub_df, weighted)
          if (is.null(result)) {
            result <- out
          } else {
            for (k in grouping_vars) {
              if (!identical(out[[k]], result[[k]])) stop("spatial_agg_era5: chunk groups not aligned on ", k)
            }
            result[, (vars) := out[, vars, with = FALSE]]
          }
          rm(out)
          gc()
        }
        rm(df_yr)
        gc()

        # Parquet dataset partitioned by year: <out_dir>/year=YYYY/part-0.parquet,
        # weather values stored as float32 (see as_float32_table()).
        # Read back with arrow::open_dataset(out_dir).
        write_dataset(as_float32_table(result, weather_vars), out_dir, format = "parquet", partitioning = "year",
                      compression = "zstd", existing_data_behavior = "overwrite")
        rm(result)
        gc()
      }

      rm(df)
      gc()
      print(paste("Year file:", basename(f), "done"))
    }

    print(paste("Saved", paste(sapply(names(freq_cols), function(fr) out_dir_for(var_label, fr)), collapse = ", ")))

  }

}

#===============================================================================
# Growing Season Length — ETCCDI index GSL
#
# Purpose:
#   Compute the growing season length (in days) for each grid cell and year,
#   following the ETCCDI definition.
#
# Algorithm:
#   For each cell × year:
#     1. After Jan 1: find the first run of >= min_spell_days consecutive days
#        with daily mean temperature > warm_threshold. The GSL start is the
#        first day of that run (DOY).
#     2. After Jul 1 (DOY 183): find the first run of >= min_spell_days
#        consecutive days with daily mean temperature <= warm_threshold. The GSL
#        end is the first day of that run (DOY).
#     3. GSL = end_doy - start_doy.
#        • If no opening spell: GSL = 0.
#        • If no closing spell after Jul 1: GSL = 365 (or 366 in leap years) - start_doy.
#
# Arguments:
#   df             : data.table with columns x, y, year, doy, and temp_col
#   temp_col       : name of the daily mean temperature column (character)
#   warm_threshold : temperature threshold in °C (default 5)
#   min_spell_days : minimum consecutive days to define a spell (default 6)
#
# Returns:
#   data.table with columns: x, y, year, gsl_days, gsl_start_doy, gsl_end_doy
#
# Aa widely cited paper justifying this definition: https://www.int-res.com/journals/cr/articles/cr019193
#
#===============================================================================

compute_gsl_dt <- function(df,
                           temp_col       = "temp_C",
                           temp_stat      = "daily_mean",
                           warm_threshold = 5,
                           min_spell_days = 6) {
  
  # df = df
  # temp_col       = "temp_C"
  # temp_stat      = "daily_mean"
  # warm_threshold = 5
  # min_spell_days = 6
  
  # Ensure data.table and sort
  setDT(df)
  setorder(df, x, y, year, doy)
  df <- df[statistic == temp_stat,]
  
  # Helper: given a logical vector `cond` and a starting DOY vector `doys`,
  # find the first DOY where a run of >= min_spell_days TRUE values begins,
  # searching only among indices where doy >= search_from_doy.
  find_first_spell_start <- function(cond, doys, search_from_doy, min_run) {
    
    # Restrict to the search window
    idx_window <- which(doys >= search_from_doy)
    if (length(idx_window) == 0L) return(NA_integer_)
    
    cond_w <- cond[idx_window]
    doys_w <- doys[idx_window]
    
    # Run-length encoding on the windowed condition
    rle_res <- rle(cond_w)
    run_lengths <- rle_res$lengths
    run_values  <- rle_res$values
    
    # Cumulative starting positions within the window
    run_ends   <- cumsum(run_lengths)
    run_starts <- c(1L, head(run_ends, -1L) + 1L)
    
    # First run of TRUE with length >= min_run
    hit <- which(run_values & run_lengths >= min_run)
    if (length(hit) == 0L) return(NA_integer_)
    
    # Return the DOY at the start of that run
    doys_w[run_starts[hit[1L]]]
  }
 
   
  # Apply per cell × year
  result <- df[
    ,
    {
      warm_flag  <- get(temp_col) > warm_threshold
      cold_flag  <- !warm_flag                        # <= warm_threshold
      
      start_doy <- find_first_spell_start(warm_flag, doy, search_from_doy = 1L,   min_run = min_spell_days)
      end_doy   <- find_first_spell_start(cold_flag, doy, search_from_doy = 183L, min_run = min_spell_days)
      
      # Maximum DOY in this year (accounts for leap years)
      max_doy <- max(doy)
      
      gsl <- fcase(
        is.na(start_doy),              0L,                          # no warm spell: no growing season
        !is.na(start_doy) & is.na(end_doy), as.integer(max_doy - start_doy + 1L),  # no closing cold spell: season to year end
        !is.na(start_doy) & !is.na(end_doy), as.integer(end_doy - start_doy)
      )
      
      .(
        gsl_days      = gsl,
        gsl_start_doy = start_doy,
        gsl_end_doy   = end_doy
      )
    },
    by = .(x, y, year)
  ]
  
  return(result[])
}

#===============================================================================

# Growing Season Windows

# Purpose:
#   For a reference period (e.g. 1971-2000), compute per-grid-cell × year the
#   start DOY and end DOY of three growing season definitions:
#   gs_mar_oct  : calendar season March 1 – October 31 (DOYs are leap-year aware)
#   gs_apr_oct  : calendar season April 1 – October 31 (DOYs are leap-year aware)
#   gs_etccdi   : spell-based ETCCDI GSL (delegates to compute_gsl_dt)

#   The result is saved to disk as:
#     growing_season_windows_{start_ref}_{end_ref}.rds
#   in output_dir, and also returned invisibly.
#
#   The downstream normals functions (compute_temperature_normals_dt,
#   compute_precipitation_normals_dt) load this file via their gs_windows
#   argument to compute growing-season averages without needing temperature data.
#

# Arguments:
#   df            : data.table with columns x, y, date, statistic, and a
#                   temperature column (the same object passed to
#                   compute_temperature_normals_dt). Must contain both
#                   daily_mean (or a substitute -- see already_celsius below)
#                   and daily_minimum statistics.
#   value_col     : name of the raw temperature column (character) -- Kelvin by
#                   default, or Celsius if already_celsius = TRUE
#   start_ref     : first year of the reference period as character, e.g. "1971"
#   end_ref       : last  year of the reference period as character, e.g. "2000"
#   output_dir    : directory where the .rds file is saved (default dir$prepared)
#   warm_threshold: Tmin threshold in °C for ETCCDI warm spell (default 5)
#   min_spell_days: minimum consecutive days for ETCCDI spell (default 6)
#   already_celsius: if TRUE, value_col is already in Celsius and the internal
#                   "- 273.15" Kelvin conversion is skipped (default FALSE,
#                   preserving prior behavior). Set TRUE when value_col is a
#                   derived substitute already in Celsius -- e.g. mean_C_sine
#                   from compute_degree_day_exposure_dt(), used in place of a
#                   real daily_mean statistic that ERA5-Land does not provide
#                   (see quality_reports/plans/eager-sprouting-deer.md).
#

# Returns (invisibly):

#   data.table with columns:
#     x, y, year,
#     gs_mar_oct_start_doy, gs_mar_oct_end_doy,
#     gs_apr_oct_start_doy, gs_apr_oct_end_doy,
#     gs_etccdi_start_doy,  gs_etccdi_end_doy,  gs_etccdi_days

#===============================================================================

compute_growing_season_windows <- function(df,
                                           value_col,
                                           start_ref,
                                           end_ref,
                                           output_dir,
                                           warm_threshold = 5,
                                           min_spell_days = 6,
                                           already_celsius = FALSE) {


  setDT(df)

  # Ensure year, month, doy and temp_C are present
  df[, `:=`(
    year  = year(date),
    month = month(date),
    doy   = yday(date),
    temp_C = if (already_celsius) get(value_col) else get(value_col) - 273.15
  )]
  
  # --- 1. Calendar windows (leap-year aware) -----------------------------------
  # For each cell × year we need the DOY of Mar-01 and Oct-31 (and Apr-01).
  # Rather than hard-coding, we derive them from the actual dates in the data.
  
  doy_lookup <- df[, .(
    gs_mar_oct_start_doy = yday(as.Date(paste0(year, "-03-01"))),
    gs_mar_oct_end_doy   = yday(as.Date(paste0(year, "-10-31"))),
    gs_apr_oct_start_doy = yday(as.Date(paste0(year, "-04-01"))),
    gs_apr_oct_end_doy   = yday(as.Date(paste0(year, "-10-31"))),
    gs_mar_aug_start_doy = yday(as.Date(paste0(year, "-03-01"))),
    gs_mar_aug_end_doy   = yday(as.Date(paste0(year, "-08-31"))),
    gs_apr_sep_start_doy = yday(as.Date(paste0(year, "-04-01"))),
    gs_apr_sep_end_doy   = yday(as.Date(paste0(year, "-09-30")))
  ), by = .(x, y, year)]
  
  doy_lookup <- unique(doy_lookup, by = c("x", "y", "year"))
  
  # --- 2. ETCCDI spell-based window -------------------------------------------
  
  # compute_gsl_dt expects temp_C and statistic columns already present in df
  
  etccdi <- compute_gsl_dt(
    df             = df,
    temp_col       = "temp_C",
    temp_stat      = "daily_mean",
    warm_threshold = warm_threshold,
    min_spell_days = min_spell_days
  )
  
  # Rename outputs to gs_etccdi_* namespace
  
  setnames(etccdi,
           old = c("gsl_days", "gsl_start_doy", "gsl_end_doy"),
           new = c("gs_etccdi_days", "gs_etccdi_start_doy", "gs_etccdi_end_doy"))
  
  
  
  # --- 3. Merge all three definitions -----------------------------------------
  
  windows <- doy_lookup[etccdi, on = .(x, y, year), nomatch = 0L]
  
  
  
  # --- 4. Save to disk ---------------------------------------------------------
  
  out_file <- file.path(
    output_dir,
    paste0("growing_season_windows_", start_ref, "_", end_ref, ".rds")
  )
  
  saveRDS(windows, out_file)
  
  message("Growing season windows saved to: ", out_file)
  
  
  
  return(invisible(windows))
  
}

#===============================================================================
# Late Frost Event Detection
#
# Purpose:
#   Identify late frost events within a seasonal window (default: Feb–May),
#   defined as a day with daily minimum temperature < 0°C that occurs
#   immediately after a warm spell of >= warm_min_days consecutive days
#   with daily minimum temperature > warm_threshold.
#
#   Each warm-spell: frost transition is one independent event.
#   The function returns one row per event, so multiple events per cell × year
#   are preserved. Aggregation to yearly / monthly / quarterly is done in
#   03_Time_Aggreg.R.
#
# Arguments:
#   df             : data.table with columns x, y, year, month, quarter, doy,
#                    date, and temp_C variable
#   tmin_col       : name of the temperature variable
#   temp_value     : name of the daily minimum temperature statistic (character)
#   warm_threshold : minimum temp_C (°C) for a day to count as warm (default 5)
#   warm_min_days  : minimum consecutive warm days to define a warm spell (default 6)
#   window_months  : integer vector of months defining the search window
#                    (default 2:5 = Feb–May)
#
# Returns:
#   data.table with one row per event, columns:
#     x, y, year, month, quarter, frost_doy, event_id
#
# References:
#   Augspurger, C.K. (2013). Reconstructing patterns of temperature, phenology,
#     and frost damage over 124 years. Ecology, 94(1), 41–50.
#   Marino, G. et al. (2011). Spring freeze risk for olive trees.
#     Agricultural and Forest Meteorology, 151(5), 565–577.
#===============================================================================

compute_late_frost_dt <- function(df,
                                  tmin_col       = "temp_C",
                                  temp_value     = "daily_minimum",
                                  warm_threshold = 5,
                                  warm_min_days  = 6,
                                  window_months  = 3:6) {
  
  # df             = df
  # tmin_col       = "temp_C"
  # temp_value     = "daily_minimum"
  # warm_threshold = 5
  # warm_min_days  = 6
  # window_months  = 3:6
  
  setDT(df)
  setorder(df, x, y, year, doy)
  
  # Restrict to the seasonal window and relevant temperature statistic
  df_window <- df[month %in% window_months & statistic == temp_value]
  
  # Process each cell × year independently
  result <- df_window[
    ,
    {
      tmin    <- get(tmin_col)
      n       <- .N
      
      # Flag days as warm (tmin > threshold) or frost (tmin < 0)
      is_warm  <- tmin > warm_threshold
      is_frost <- tmin < 0
      
      # Run-length encoding to identify consecutive warm spells
      rle_warm       <- rle(is_warm)
      run_lengths    <- rle_warm$lengths
      run_values     <- rle_warm$values
      run_ends       <- cumsum(run_lengths)
      run_starts     <- c(1L, head(run_ends, -1L) + 1L)
      
      # Identify warm spell runs of sufficient length
      warm_spell_runs <- which(run_values & run_lengths >= warm_min_days)
      
      events <- list()
      
      for (i in seq_along(warm_spell_runs)) {
        
        ws            <- warm_spell_runs[i]
        spell_end_idx <- run_ends[ws]
        
        # Gap runs from the day after this warm spell ends ...
        gap_start <- spell_end_idx + 1L
        
        # ... to the day before the next warm spell starts (or end of window)
        if (i < length(warm_spell_runs)) {
          next_ws       <- warm_spell_runs[i + 1L]
          gap_end       <- run_starts[next_ws] - 1L
        } else {
          gap_end <- n
        }
        
        # Scan the gap for the first frost day only
        if (gap_start <= gap_end) {
          gap_indices  <- gap_start:gap_end
          first_frost  <- gap_indices[is_frost[gap_indices]][1L]
          
          if (!is.na(first_frost)) {
            events <- c(events, list(data.table(
              frost_doy = doy[first_frost],
              month     = month[first_frost],
              quarter   = quarter[first_frost]
            )))
          }
        }
      }
      
      
      if (length(events) == 0L) {
        # No events: return empty table with correct schema
        data.table(
          frost_doy = integer(0),
          month     = integer(0),
          quarter   = integer(0)
        )
      } else {
        rbindlist(events)
      }
    },
    by = .(x, y, year)
  ]
  
  # Add a sequential event ID within each cell × year
  result[, event_id := seq_len(.N), by = .(x, y, year)]
  
  return(result[])
}

#===============================================================================
# Late Frost Intensity Index [NEW]
#
# Purpose:
#   For each grid cell × year, compute the accumulated degree days of mean
#   temperature above a threshold ZZ, over the days between:
#     - the START of the first qualifying warm spell (>= warm_min_days consecutive
#       days with daily minimum temperature > warm_threshold), and
#     - the LAST spring frost day (daily minimum temperature < 0°C) occurring
#       within frost_months.
#
#   This measures the phenological heat exposure before the last damaging frost:
#   a high value means vegetation had accumulated substantial warmth before being
#   hit by frost (high damage potential); a low value means the frost came early
#   in the season before much growth had occurred.
#
# Return values:
#   - late_frost_intensity_ddays : accumulated degree days (mean temp above ZZ)
#                                  between warm spell start and last spring frost.
#                                  0 if no spring frost exists.
#                                  NA if no warm spell precedes the last frost.
#   - late_frost_last_spring_doy : DOY of the last spring frost day.
#                                  NA if no spring frost exists.
#
# Arguments:
#   df                : data.table with columns x, y, year, month, doy, temp_C,
#                       statistic
#   temp_col          : name of the temperature value column (character),
#                       default "temp_C"
#   stat_tmin         : statistic label for daily minimum temperature, used to
#                       define the warm spell and frost criterion (character),
#                       default "daily_minimum"
#   stat_tmean        : statistic label for daily mean temperature, used to
#                       accumulate degree days (character),
#                       default "daily_mean"
#   warm_threshold    : minimum tmin (°C) for a day to count towards a warm spell,
#                       default 5
#   warm_min_days     : minimum consecutive days above warm_threshold to qualify
#                       as a warm spell, default 6
#   dd_threshold      : base temperature (°C) for degree day accumulation,
#                       default 5
#   frost_months      : integer vector of months within which the last spring
#                       frost is searched, default 3:6 (March–June)
#

#===============================================================================

compute_late_frost_intensity_dt <- function(df,
                                            temp_col       = "temp_C",
                                            stat_tmin      = "daily_minimum",
                                            stat_tmean     = "daily_mean",
                                            warm_threshold = 5,
                                            warm_min_days  = 6,
                                            dd_threshold   = 5,
                                            frost_months   = 3:6) {
  
  # temp_col       = "temp_C"
  # stat_tmin      = "daily_minimum"
  # stat_tmean     = "daily_mean"
  # warm_threshold = 5
  # warm_min_days  = 6
  # dd_threshold   = 5
  # frost_months   = 3:6
  
  setDT(df)
  setorder(df, x, y, year, doy)
  
  # --- 1. Extract the two required daily series as separate wide tables -------
  
  # Minimum temperature series: used for warm spell detection and frost criterion
  df_tmin <- df[statistic == stat_tmin, .(x, y, year, doy, month, tmin = get(temp_col))]
  
  # Mean temperature series: used for degree day accumulation
  df_tmean <- df[statistic == stat_tmean, .(x, y, year, doy, tmean = get(temp_col))]
  
  # Merge into one wide daily table (one row per cell × year × doy)
  df_wide <- df_tmin[df_tmean, on = .(x, y, year, doy), nomatch = 0L]
  
  # --- 2. Process each cell × year -------------------------------------------
  
  result <- df_wide[
    ,
    {
      # ---- 2a. Find DOY of warm spell start ----------------------------------
      # Search over the full year (warm spell can start at any point)
      is_warm     <- tmin > warm_threshold
      rle_warm    <- rle(is_warm)
      run_lengths <- rle_warm$lengths
      run_values  <- rle_warm$values
      run_ends    <- cumsum(run_lengths)
      run_starts  <- c(1L, head(run_ends, -1L) + 1L)
      
      # First qualifying warm spell (anywhere in the year)
      first_ws_idx <- which(run_values & run_lengths >= warm_min_days)[1L]
      
      warm_spell_start_doy <- if (!is.na(first_ws_idx)) {
        doy[run_starts[first_ws_idx]]
      } else {
        NA_integer_
      }
      
      # ---- 2b. Find DOY of last spring frost ---------------------------------
      # Frost = tmin < 0, restricted to frost_months
      in_frost_window <- month %in% frost_months
      is_frost        <- tmin < 0
      
      frost_doys_in_window <- doy[in_frost_window & is_frost]
      
      last_frost_doy <- if (length(frost_doys_in_window) > 0L) {
        max(frost_doys_in_window)
      } else {
        NA_integer_
      }
      
      # ---- 2c. Compute accumulated degree days between the two events --------
      intensity <- fcase(
        # No spring frost at all: intensity = 0
        is.na(last_frost_doy),
        0,
        # Spring frost exists but no warm spell precedes it: intensity = NA
        is.na(warm_spell_start_doy) | warm_spell_start_doy >= last_frost_doy,
        NA_real_,
        # Normal case: accumulate degree days between warm spell start and last frost
        default = sum(
          pmax(tmean[doy >= warm_spell_start_doy & doy <= last_frost_doy] - dd_threshold, 0),
          na.rm = TRUE
        )
      )
      
      .(
        late_frost_intensity_ddays = intensity,
        late_frost_last_spring_doy = last_frost_doy,
        late_frost_warm_spell_start = warm_spell_start_doy
      )
    },
    by = .(x, y, year)
  ]

  return(result[])
}

#===============================================================================
# Degree-Day Exposure Bins (sine interpolation between Tmin/Tmax)
#
# Purpose:
#   Interpolates a sub-daily temperature trajectory between each day's minimum
#   and maximum temperature using a double sine curve -- rising from today's
#   Tmin to today's Tmax over the first half of the day, falling from today's
#   Tmax to tomorrow's Tmin over the second half -- then bins that trajectory
#   into 1C exposure bins (hours spent in each bin). This is the method
#   described in Ortiz-Bobea (2021, Handbook of Agricultural Economics, Ch. 76,
#   section 4.3, Fig. 6), ported from ortiz-bobea-handbook/functions.R's
#   fun$sine.approx + fun$exposuretobins into this pipeline's data.table 
#   long-format conventions. Ortiz-Bobea operates on raster-stack matrices one
#   month at a time and relies on a globally-continuous phase vector to get the
#   rising/falling halves right implicitly; here each (x, y, date) row is
#   independent, so the rising half explicitly uses sin(phase) (ramping -1 to
#   +1, matching Tmin to Tmax) and the falling half explicitly uses
#   -sin(phase) (ramping +1 to -1, matching Tmax to tomorrow's Tmin) over the
#   same shared phase vector -- algebraically identical to the source
#   procedure's continuous-phase trick, just made explicit per-row.
#
#   Also returns mean_C_sine, the arithmetic mean of the interpolated sub-daily
#   points. This is analytically equivalent to (tmin+tmax)/2 in the continuous
#   limit (the average of sin(phase) over a half period is exactly zero), so it
#   is a legitimate substitute wherever a "daily_mean" statistic is required
#   but was not downloaded.
#
# Arguments:
#   df         : data.table with one row per (x, y, date), and Celsius
#                tmin_col / tmax_col columns (already converted from Kelvin
#                upstream, same convention as every other _dt function here)
#   tmin_col   : name of the daily minimum temperature column (Celsius)
#   tmax_col   : name of the daily maximum temperature column (Celsius)
#   trez       : sub-daily time resolution in hours (default 15/60 = 15
#                minutes, matching Ortiz-Bobea's own choice)
#   bins       : integer vector of bin labels/midpoints (default -15:45, i.e.
#                60 1-degree bins from -15C to 45C -- France-appropriate,
#                narrower than Ortiz-Bobea's US-wide -10:50)
#   chunk_size : number of (x,y,date) rows processed per matrix chunk (default
#                500, matching Ortiz-Bobea's own chunking, to bound peak
#                memory on a multi-decade table)
#
# Returns:
#   data.table with one row per (x, y, date):
#     x, y, date, mean_C_sine, bin_<label1>, bin_<label2>, ..., bin_<labelN>
#   where each bin_<label> column is hours (summing to 24 per row), and labels
#   follow Ortiz-Bobea's own negative-sign convention (gsub("-","m",...)) so
#   column names stay syntactically simple, e.g. bin_m15, bin_m1, bin_0, bin_45.
#===============================================================================

compute_degree_day_exposure_dt <- function(df,
                                           tmin_col = "tmin_C",
                                           tmax_col = "tmax_C",
                                           trez = 15/60,
                                           bins = -15:45,
                                           chunk_size = 500) {

  # df = tmin_tmax_wide
  # tmin_col = "tmin_C"
  # tmax_col = "tmax_C"
  # trez = 15/60
  # bins = -15:45
  # chunk_size = 500

  setDT(df)
  setorder(df, x, y, date)

  # --- 1. Next day's Tmin (per cell), with end-of-series fallback -------------
  # (mirrors Ortiz-Bobea's own fallback of duplicating the last day when no
  # following month exists, 1_weather_data.R ~line 528)
  df[, tmin_next := shift(get(tmin_col), n = 1L, type = "lead"), by = .(x, y)]
  df[is.na(tmin_next), tmin_next := get(tmin_col)]

  tmin      <- df[[tmin_col]]
  tmax      <- df[[tmax_col]]
  tmin_next <- df[["tmin_next"]]
  n         <- nrow(df)

  # --- 2. Shared sub-daily phase vector -----------------------------------
  # npts_half points spanning a half period (-pi/2 to +pi/2, exclusive of the
  # endpoint that belongs to the next half), matching fun$sine.approx's
  # B = 2*pi/24, C = pi/2 convention.
  npts_half <- round(12 / trez)  # e.g. 48 for 15-min resolution
  phase     <- seq(-pi/2, pi/2, length.out = npts_half + 1L)[seq_len(npts_half)]
  sin_phase <- sin(phase)  # rising half: -1 -> +1; falling half uses -sin_phase (+1 -> -1)

  # Wide base grid so no realistic reading falls outside it; folded into the
  # bins[1] / bins[length(bins)] edge labels below (same left/right
  # aggregation as fun$exposuretobins)
  binsbase   <- seq(-150.5, 150.5, by = 1)
  nbins_base <- length(binsbase) - 1L
  binsmid    <- binsbase[-length(binsbase)] + 0.5

  bin_names <- paste0("bin_", gsub("-", "m", as.character(bins)))
  left_idx  <- seq_len(match(bins[1], binsmid))
  right_idx <- match(bins[length(bins)], binsmid):nbins_base
  mid_idx   <- match(bins[2], binsmid):match(bins[length(bins) - 1L], binsmid)

  # --- 3. Interpolate + bin in chunks (bounds peak matrix memory) -------------
  n_chunks     <- ceiling(n / chunk_size)
  bin_mat_list <- vector("list", n_chunks)
  mean_list    <- vector("list", n_chunks)

  for (ch in seq_len(n_chunks)) {
    rows <- (((ch - 1L) * chunk_size) + 1L):min(ch * chunk_size, n)

    mean1 <- (tmax[rows] + tmin[rows]) / 2
    amp1  <- (tmax[rows] - tmin[rows]) / 2
    mean2 <- (tmax[rows] + tmin_next[rows]) / 2
    amp2  <- (tmax[rows] - tmin_next[rows]) / 2

    rising  <- outer(amp1,  sin_phase) + mean1   # rows x npts_half, Tmin -> Tmax
    falling <- mean2 - outer(amp2, sin_phase)    # rows x npts_half, Tmax -> next Tmin
    traj    <- cbind(rising, falling)            # rows x (2*npts_half)

    # Mean of the sub-daily trajectory (~ (tmin+tmax)/2, see header note)
    mean_list[[ch]] <- rowMeans(traj)

    # Bin each row's trajectory (fun$exposuretobins's exact mechanism)
    binned <- matrix(findInterval(traj, binsbase, rightmost.closed = TRUE), nrow = nrow(traj))
    counts <- t(apply(binned, 1, tabulate, nbins = nbins_base))
    hours  <- counts * trez

    left  <- rowSums(hours[, left_idx,  drop = FALSE])
    right <- rowSums(hours[, right_idx, drop = FALSE])
    mid   <- hours[, mid_idx, drop = FALSE]

    out <- cbind(left, mid, right)
    colnames(out) <- bin_names
    bin_mat_list[[ch]] <- out
  }

  bin_mat     <- do.call(rbind, bin_mat_list)
  mean_C_sine <- do.call(c, mean_list)

  result <- cbind(
    df[, .(x, y, date)],
    data.table(mean_C_sine = mean_C_sine),
    as.data.table(bin_mat)
  )

  df[, tmin_next := NULL]

  return(result[])
}

#===============================================================================
# Degree Days from Exposure Bins
#
# Purpose:
#   Converts summed bin-exposure hours (already aggregated to whatever period
#   is desired -- a month, a quarter, a year, a growing-season window) into
#   degree-days above a set of thresholds:
#
#     DD_above_T = sum over bins k with midpoint > T of (midpoint_k - T) * hours_k / 24
#
#   the same piecewise-linear approximation this pipeline's earlier crude
#   daily-sum degree-day code used (sum of (temp - T) on days above T), now
#   computed against the sub-daily exposure histogram from
#   compute_degree_day_exposure_dt() instead of a single daily value. This is
#   linear in hours_k, so it is correct -- and far cheaper -- to sum bin-hours
#   across days to the desired grouping BEFORE calling this function, rather
#   than computing per-day degree-days and summing those afterward.
#
# Arguments:
#   df         : data.table already carrying summed bin_<label> columns
#                (matching the naming convention of
#                compute_degree_day_exposure_dt()'s output), one row per
#                unique combination of the `by` grouping columns
#   bins       : the same integer vector of bin labels/midpoints that
#                compute_degree_day_exposure_dt() was called with (default
#                -15:45) -- used to derive both the bin_<label> column names
#                and their numeric midpoints
#   thresholds : integer vector of degree-day thresholds to compute (default
#                0:35, matching the pipeline's existing dd_above00..35 sweep)
#   by         : character vector of grouping columns already present in df
#                (e.g. c("x","y","year","month"))
#
# Returns:
#   data.table with one row per unique `by` combination, columns:
#     <by columns>, dd_above00, dd_above01, ..., dd_above<max(thresholds)>
#===============================================================================

degree_days_from_bins_dt <- function(df,
                                     bins = -15:45,
                                     thresholds = 0:35,
                                     by) {

  # df = df
  # bins = -15:45
  # thresholds = 0:35
  # by = c("x","y","year","month")

  setDT(df)

  bin_cols <- paste0("bin_", gsub("-", "m", as.character(bins)))
  bin_mat  <- as.matrix(df[, ..bin_cols])

  dd_mat <- sapply(thresholds, function(t) {
    weights <- pmax(bins - t, 0)
    as.vector(bin_mat %*% weights) / 24
  })
  colnames(dd_mat) <- paste0("dd_above", sprintf("%02d", thresholds))

  cbind(df[, ..by], as.data.table(dd_mat))
}

#===============================================================================
# Days Above Threshold from Exposure Bins
#
# Purpose:
#   Companion to degree_days_from_bins_dt() -- converts summed bin-exposure
#   hours into a FRACTION-OF-DAY count above a set of thresholds, rather than
#   a degree-day sum:
#
#     days_above_T = sum over bins k with midpoint > T of hours_k / 24
#
#   Unlike a binary daily-mean comparison, a day where only part of the
#   sub-daily trajectory exceeds T contributes only that fraction of a day --
#   consistent with the same sine-interpolation exposure architecture used for
#   degree days. As with degree_days_from_bins_dt(), bin-hours must already be
#   summed to the desired grouping (a month, a quarter, a year, a growing-
#   season window) before calling this function.
#
# Arguments:
#   df         : data.table already carrying summed bin_<label> columns
#                (matching the naming convention of
#                compute_degree_day_exposure_dt()'s output), one row per
#                unique combination of the `by` grouping columns
#   bins       : the same integer vector of bin labels/midpoints that
#                compute_degree_day_exposure_dt() was called with (default
#                -15:45)
#   thresholds : integer vector of thresholds to compute (default 0:35,
#                matching the pipeline's dd_above00..35 sweep)
#   by         : character vector of grouping columns already present in df
#                (e.g. c("x","y","year","month"))
#
# Returns:
#   data.table with one row per unique `by` combination, columns:
#     <by columns>, days_above00, days_above01, ..., days_above<max(thresholds)>
#===============================================================================

days_above_from_bins_dt <- function(df,
                                    bins = -15:45,
                                    thresholds = 0:35,
                                    by) {

  setDT(df)

  bin_cols <- paste0("bin_", gsub("-", "m", as.character(bins)))
  bin_mat  <- as.matrix(df[, ..bin_cols])

  days_mat <- sapply(thresholds, function(t) {
    weights <- as.numeric(bins > t)
    as.vector(bin_mat %*% weights) / 24
  })
  colnames(days_mat) <- paste0("days_above", sprintf("%02d", thresholds))

  cbind(df[, ..by], as.data.table(days_mat))
}

#===============================================================================
# Join spatially aggregated temperature + precipitation into one wide table
#
# Purpose:
#   For ONE spatial level x frequency, reads the two Parquet datasets written
#   by spatial_agg_era5() (era5_temperature_... and era5_precipitation_...,
#   each partitioned by year) and writes one row per spatial unit x period:
#     - temperature is long by `statistic` (daily_minimum / daily_maximum /
#       daily_mean); statistic-specific columns are spread wide with a tmin_ /
#       tmax_ / tmean_ prefix;
#     - statistic-INVARIANT columns (degree days, days above threshold, late
#       frost, growing-season length, growing-season DD) carry the same value
#       on every statistic row (03_Time_Aggreg.R joins them by x, y, period
#       only), so they are kept once, unprefixed -- checked, not assumed: the
#       function stops if they differ across statistics;
#     - precipitation (single statistic, daily_sum) is joined on the period
#       keys, unprefixed.
#   Processed one year partition at a time, so memory stays bounded for long
#   periods at the weekly x communes level.
#
# Arguments:
#   dir_final / dir_out : input folder (dir$final) and output folder
#   spatial_level       : "communes" / "codes_postaux" / "pra" / "ra"
#   freq_label          : "yearly" / "quarterly" / "monthly" / "weekly"
#   start_year ... end_reference_year : period tags in the 04 output names
#
# Writes the Parquet dataset
#   <dir_out>/era5_<level>_<freq>_<start>_<end>_reference_<sr>_<er>/year=YYYY/part-0.parquet
#===============================================================================

join_spatial_outputs <- function(dir_final, dir_out, spatial_level, freq_label,
                                 start_year, end_year,
                                 start_reference_year, end_reference_year) {

  tag <- paste0(spatial_level, "_", freq_label, "_", start_year, "_", end_year,
                "_reference_", start_reference_year, "_", end_reference_year)
  temp_dir   <- here(dir_final, paste0("era5_temperature_", tag))
  precip_dir <- here(dir_final, paste0("era5_precipitation_", tag))
  missing <- c(temp_dir, precip_dir)[!dir.exists(c(temp_dir, precip_dir))]
  if (length(missing) > 0L) stop("Missing input for ", spatial_level, " / ", freq_label, ": ", paste(missing, collapse = ", "))

  temp_ds   <- open_dataset(temp_dir)
  precip_ds <- open_dataset(precip_dir)

  invariant_pattern <- "^(dd_above|days_above|late_frost|gsl_|gs_.*_(dd_above|days_above))"
  stat_prefix <- c(daily_minimum = "tmin_", daily_maximum = "tmax_", daily_mean = "tmean_")

  out_dir <- here(dir_out, paste0("era5_", tag))
  unlink(out_dir, recursive = TRUE) # no stale year partitions from an earlier run
  n_rows <- 0L

  years <- sort(unique(collect(distinct(temp_ds, year))$year))

  for (yr in years) {

    temp   <- as.data.table(collect(filter(temp_ds, year == yr)))
    precip <- as.data.table(collect(filter(precip_ds, year == yr)))

    # reference_period / variable are labels, not keys: dropped here,
    # reference_period is re-added as a constant below.
    temp[, intersect(c("variable", "reference_period"), names(temp)) := NULL]
    period_keys <- intersect(c("unit_id", "unit_label", "year", "month", "quarter", "week", "week_start", "freq"),
                             names(temp))
    value_cols     <- setdiff(names(temp), c(period_keys, "statistic"))
    invariant_cols <- grep(invariant_pattern, value_cols, value = TRUE)
    specific_cols  <- setdiff(value_cols, invariant_cols)

    # Invariant columns: verify identical across statistics, then keep one copy
    if (length(invariant_cols) > 0L) {
      spread <- temp[, lapply(.SD, function(z) if (all(is.na(z))) 0 else max(z, na.rm = TRUE) - min(z, na.rm = TRUE)),
                     by = period_keys, .SDcols = invariant_cols]
      max_spread <- max(as.matrix(spread[, ..invariant_cols]))
      if (max_spread > 1e-9) {
        stop("Columns assumed statistic-invariant differ across statistics (max spread ", max_spread,
             ") for ", spatial_level, " / ", freq_label, " / ", yr)
      }
      rm(spread)
    }
    invariant <- unique(temp[, c(period_keys, invariant_cols), with = FALSE], by = period_keys)

    # Statistic-specific columns: one prefixed block per statistic, merged on the period keys
    stat_blocks <- lapply(intersect(names(stat_prefix), unique(temp$statistic)), function(s) {
      block <- temp[statistic == s, c(period_keys, specific_cols), with = FALSE]
      setnames(block, specific_cols, paste0(stat_prefix[[s]], specific_cols))
      block
    })
    wide <- Reduce(function(a, b) merge(a, b, by = period_keys, all = TRUE), c(list(invariant), stat_blocks))
    rm(temp, stat_blocks, invariant)

    # Precipitation: drop its own labels, join on the shared period keys
    precip[, intersect(c("variable", "statistic", "reference_period"), names(precip)) := NULL]
    precip_keys <- intersect(period_keys, names(precip))
    wide <- merge(wide, precip, by = precip_keys, all = TRUE, suffixes = c("", "_precip"))
    rm(precip)

    # Checks: one row per unit x period, no duplicated column names
    wide[, reference_period := paste(start_reference_year, end_reference_year, sep = "_")]
    unit_period <- setdiff(period_keys, "unit_label")
    if (anyDuplicated(wide[, ..unit_period]) > 0L) stop("Duplicate unit x period rows for ", spatial_level, " / ", freq_label, " / ", yr)
    if (anyDuplicated(names(wide)) > 0L) stop("Duplicate column names for ", spatial_level, " / ", freq_label)

    setorderv(wide, intersect(c("unit_id", "quarter", "month", "week"), names(wide)))
    write_dataset(as_float32_table(wide, setdiff(names(wide), c(period_keys, "reference_period"))),
                  out_dir, format = "parquet", partitioning = "year",
                  compression = "zstd", existing_data_behavior = "overwrite")
    n_rows <- n_rows + nrow(wide)
    n_cols <- ncol(wide)
    rm(wide)
    gc()
  }

  print(paste("Saved", out_dir, "--", n_rows, "rows x", n_cols, "columns"))
  invisible(out_dir)
}
