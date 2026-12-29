#===============================================================================
# Description: Create daily weather normals for each grid cells
#===============================================================================

# Clean memory 
rm(list=ls())
gc()

# Load package
if (!require("pacman")) install.packages("pacman")
pacman::p_load(ecmwfr, tidyverse, dplyr, purrr, terra, maps, here, ncdf4, raster, climate, devtools, lubridate,
               sf, sp, rnaturalearth, rnaturalearthdata, Matrix, slider, data.table)#test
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


# Execute script "00_Functions.R" to load functions
source(here(dir$script, "00_Functions.R"))

params <- tribble(
  ~variable,        ~statistic,
  "2m_temperature", "daily_minimum",
  "2m_temperature", "daily_maximum",
  "total_precipitation", "daily_sum"
)

# Temperature statistics that get normals: the downloaded ones plus daily_mean,
# which has no source files (ERA5-Land does not provide it) and is derived from
# Tmin/Tmax in Step A below. Kept out of `params`, which lists files to read.
params_temperature <- params %>%
  filter(variable == "2m_temperature") %>%
  bind_rows(tibble(variable = "2m_temperature", statistic = "daily_mean"))

#===============================================================================
# 1) Combine all ncdf files in a dataframe to get all daily observations 
# in a single object and then compute historical weather for temperature ------
#===============================================================================

# Temperature first
start_date <- ymd("2023-01-01")
end_date <- ymd("2024-12-31")

# Number of grid cells processed together. Every normal is computed cell by
# cell, so the grid is split into blocks of contiguous cells and the blocks are
# run one after the other: peak memory is set by the block size, not by the
# full grid (the rolling-percentile step alone copies each daily row 15 times,
# ~130 GB per statistic for a 30-year reference on the full grid). Results do
# not depend on this value. Lower it if memory runs out, raise it for speed.
cells_per_block <- 500

# Read the daily files of the reference period ONCE (x, y, date, value; a few
# GB per statistic for 30 years), then work on one block of cells at a time.
raw_daily <- params %>%
  mutate(data = map2(variable, statistic, ~ process_era5_files(dir$source, .x, .y, start_date, end_date) %>%
                       do.call(rbind, .)))
raw_daily <- setNames(raw_daily$data, paste(raw_daily$variable, raw_daily$statistic, sep = "_"))

# Blocks are contiguous in (x, y) order, so binding the blocks' outputs (each
# sorted by x, y, ...) gives the same row order as computing on the full grid.
cells <- bind_rows(lapply(raw_daily, function(d) distinct(d, x, y))) %>%
  distinct(x, y) %>%
  arrange(x, y) %>%
  mutate(block = ceiling(row_number() / cells_per_block))
n_blocks <- max(cells$block)
block_out <- vector("list", n_blocks)
block_tmp_dir <- file.path(tempdir(), "gs_windows_blocks")
dir.create(block_tmp_dir, showWarnings = FALSE)

#===============================================================================
# ---- START of the loop over blocks of cells (body below, not indented) -------
#===============================================================================
for (b in seq_len(n_blocks)) {

message("02 normals: block ", b, " / ", n_blocks)
block_cells <- cells %>% filter(block == b) %>% dplyr::select(x, y)
raw_block <- lapply(raw_daily, function(d) semi_join(d, block_cells, by = c("x", "y")))

# --- Step A: Build growing season windows using a daily-mean substitute -----
# ERA5-Land no longer provides a real daily_mean statistic (dropped 2026-09-04,
# see quality_reports/plans/ancient-fluttering-cray.md). mean_C_sine from
# compute_degree_day_exposure_dt() -- the arithmetic mean of the sine-
# interpolated sub-daily trajectory between Tmin/Tmax -- is a mathematically
# legitimate daily_mean substitute (analytically ~ (tmin+tmax)/2; see
# quality_reports/plans/eager-sprouting-deer.md), so we load tmin/tmax,
# interpolate once, and derive gs_windows from that. The full bin-exposure
# output (degree_day_exposure_ref) is kept for the degree-day normals below.
tmin_ref <- raw_block[["2m_temperature_daily_minimum"]] %>%
  transmute(x, y, date, tmin_C = `2m_temperature_daily_minimum` - 273.15)

tmax_ref <- raw_block[["2m_temperature_daily_maximum"]] %>%
  transmute(x, y, date, tmax_C = `2m_temperature_daily_maximum` - 273.15)

tmin_tmax_ref <- inner_join(tmin_ref, tmax_ref, by = c("x", "y", "date"))
rm(tmin_ref, tmax_ref); gc()

degree_day_exposure_ref <- compute_degree_day_exposure_dt(
  df       = tmin_tmax_ref,
  tmin_col = "tmin_C",
  tmax_col = "tmax_C"
)
rm(tmin_tmax_ref); gc()

df_mean_for_gs <- degree_day_exposure_ref %>%
  dplyr::select(x, y, date, mean_C_sine) %>%
  mutate(statistic = "daily_mean")

compute_growing_season_windows(
  df              = df_mean_for_gs,
  value_col       = "mean_C_sine",   # already Celsius -- see already_celsius below
  start_ref       = as.character(year(start_date)),
  end_ref         = as.character(year(end_date)),
  output_dir      = block_tmp_dir, # this block's windows; all blocks saved together after the loop
  already_celsius = TRUE
)
rm(df_mean_for_gs); gc()

# Load the saved windows to pass into the normals functions
gs_windows <- readRDS(file.path(
  block_tmp_dir,
  paste0("growing_season_windows_", year(start_date), "_", year(end_date), ".rds")
))

# --- Step B: Loop over each temperature statistic and compute normals
climate_normals_temperature <- params_temperature %>%
  mutate(
    output = map2(variable, statistic, ~{
      
      # 1) This block's daily data: read once before the loop, except daily_mean,
      # which is mean_C_sine from Step A (already in Celsius) -- the same series
      # 03_Time_Aggreg.R uses for its daily_mean rows
      is_derived <- .y == "daily_mean"
      df_weather <- if (is_derived) {
        dplyr::select(degree_day_exposure_ref, x, y, date, mean_C_sine)
      } else {
        raw_block[[paste(.x, .y, sep = "_")]]
      }
      df_weather <- df_weather %>%
        mutate(variable = .x, statistic = .y)

      # 2) Compute normals function in script 00_Functions.R
      compute_temperature_normals_dt(
        df = df_weather,
        value_col = if (is_derived) "mean_C_sine" else paste(.x, .y, sep = "_"),
        already_celsius = is_derived,
        rolling_window = 7,
        percentiles = c(0.01, 0.05, 0.10, 0.25, 0.50, 0.75, 0.90, 0.95, 0.99),
        gs_windows = gs_windows
        )
    })
  )


# Combine results
# combine all rolling tables, keeping .id = index
all_rolling <- map_dfr(climate_normals_temperature$output, "rolling", .id = "id")
all_normals <- map_dfr(climate_normals_temperature$output, "normals", .id = "id") 
all_gs_temp <- map_dfr(climate_normals_temperature$output, "gs_temp_normals", .id = "id")

# join with params by id
# First: add id to params too
params2 <- params_temperature %>%
  mutate(id = as.character(row_number()))

# Now left join:
normales_temperature_df <- all_normals %>% 
  left_join(params2, by = "id") %>% 
  dplyr::select(-id) %>% 
  arrange(x, y, variable, statistic, freq, quarter, month, week) %>%
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>%
  dplyr::select(x, y, reference_period, variable, statistic, freq, quarter, month, week, everything())

rolling_temperature_percentiles_df <- all_rolling %>%
  left_join(params2, by = "id") %>% 
  rename(month = target_month,
         day = target_day) %>%
  rename_with(
    .fn = function(x) {
      percent_cols <- gsub("%", "", x)
      paste0("p0.", sprintf("%02d", as.numeric(percent_cols)))
    },
    .cols = matches("^[0-9]+%$")
  ) %>% 
  dplyr::select(-id) %>% 
  arrange(x, y, day, month, statistic) %>% 
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>% 
  dplyr::select(x, y, reference_period, variable, statistic, day, month, everything())

# Growing season temperature normals: one row per (x, y, statistic).
# gs_etccdi_avg_start_doy / _end_doy / _days are identical across statistics
# (they come from the shared gs_windows object) but are kept here for convenience.
gs_temperature_normals_df <- all_gs_temp %>%
  left_join(params2, by = "id") %>%
  dplyr::select(-id) %>%
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>%
  arrange(x, y, variable, statistic) %>%
  dplyr::select(x, y, reference_period, variable, statistic, everything())

# check_temp <- nomales_temperature_df %>%
#   filter(freq == "historical") %>% 
#   mutate(
#    hot_days = days_bin_24_27 + days_bin_27_30 + days_bin_greater_30 
#   )
#  
# ggplot(data = check_temp, aes(x=x, y=y, color = hot_days, fill = hot_days))+
#   geom_tile() +
#   scale_fill_viridis_c() +
#   scale_color_viridis_c() +
#   theme_bw() +
#   labs(x = "Longitude",
#        y = "Latitude") +
#   theme(legend.position = "bottom")


#===============================================================================
# 2) Combine all ncdf files in a dataframe to get all daily observations 
# in a single object and then compute historical weather for precipitations ------
#===============================================================================


# Loop for each row in params
climate_normals_precipitation <- params %>%
  filter(
    variable == "total_precipitation"
  ) %>% 
  mutate(
    output = map2(variable, statistic, ~{
      
      # 1) This block's daily ERA5 data (read once before the loop)
      df_weather <- raw_block[[paste(.x, .y, sep = "_")]] %>%
        mutate(variable = .x,
               statistic = .y)

      # 2) Compute normals using function in script 00_Functions.R
      compute_precipitation_normals_dt(
        df = df_weather,
        value_col = paste(.x, .y, sep = "_"),
        gs_windows = gs_windows
      )
    })
  )

normales_precipitation_df <- map_dfr(climate_normals_precipitation$output, "result", .id = "id") %>% 
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>% 
  arrange(x, y, reference_period, freq, month, quarter, week) %>%
  dplyr::select(x, y, reference_period, freq, month, quarter, week, everything())

# Growing season precipitation normals: one row per (x, y).
# Season window dates (ETCCDI) come from gs_windows and are already saved;
# they are not repeated here since they live in gs_temperature_normals_df.
gs_precipitation_normals_df <- map_dfr(climate_normals_precipitation$output, "gs_precip_normals", .id = "id") %>%
  dplyr::select(-id) %>%
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>%
  arrange(x, y) %>%
  dplyr::select(x, y, reference_period, everything())

# check_prec <- normales_precipitation_df %>% 
#   filter(freq == "yearly") 
# 
# ggplot(data = check_prec, aes(x=x, y=y, color = avg_wet_days, fill = avg_wet_days))+
#   geom_tile() +
#   scale_fill_viridis_c() +
#   scale_color_viridis_c() +
#   theme_bw() +
#   labs(x = "Longitude",
#        y = "Latitude") +
#   theme(legend.position = "bottom")

#===============================================================================
# 2b) Climatic normals of degree-day exposure ------
# Sine-interpolation bin-exposure degree-days (Ortiz-Bobea method), computed
# from degree_day_exposure_ref (built in Step A above). See
# quality_reports/plans/eager-sprouting-deer.md for the full method.
#===============================================================================

bin_cols <- grep("^bin_", names(degree_day_exposure_ref), value = TRUE)
setDT(degree_day_exposure_ref)
degree_day_exposure_ref[, `:=`(year = year(date), month = month(date), quarter = quarter(date), doy = yday(date))]

# --- Monthly / quarterly / historical (freq convention matches compute_temperature_normals_dt) ---
dd_bins_monthly_avg <- degree_day_exposure_ref[, lapply(.SD, sum), by = .(x, y, year, month), .SDcols = bin_cols][
  , lapply(.SD, mean), by = .(x, y, month), .SDcols = bin_cols]
dd_normals_monthly <- degree_days_from_bins_dt(dd_bins_monthly_avg, by = c("x", "y", "month")) %>%
  mutate(freq = "monthly", quarter = NA_real_)

dd_bins_quarterly_avg <- degree_day_exposure_ref[, lapply(.SD, sum), by = .(x, y, year, quarter), .SDcols = bin_cols][
  , lapply(.SD, mean), by = .(x, y, quarter), .SDcols = bin_cols]
dd_normals_quarterly <- degree_days_from_bins_dt(dd_bins_quarterly_avg, by = c("x", "y", "quarter")) %>%
  mutate(freq = "quarterly", month = NA_real_)

# Weekly: ISO 8601 weeks, complete weeks only, summed per ISO year then
# averaged (week 53 over the reference years that have one)
add_iso_week_cols_dt(degree_day_exposure_ref)
dd_bins_weekly_avg <- degree_day_exposure_ref[complete_week == TRUE, lapply(.SD, sum), by = .(x, y, iso_year, week), .SDcols = bin_cols][
  , lapply(.SD, mean), by = .(x, y, week), .SDcols = bin_cols]
dd_normals_weekly <- degree_days_from_bins_dt(dd_bins_weekly_avg, by = c("x", "y", "week")) %>%
  mutate(freq = "weekly", month = NA_real_, quarter = NA_real_)

dd_bins_yearly <- degree_day_exposure_ref[, lapply(.SD, sum), by = .(x, y, year), .SDcols = bin_cols]
dd_bins_historical_avg <- dd_bins_yearly[, lapply(.SD, mean), by = .(x, y), .SDcols = bin_cols]
dd_normals_historical <- degree_days_from_bins_dt(dd_bins_historical_avg, by = c("x", "y")) %>%
  mutate(freq = "historical", month = NA_real_, quarter = NA_real_)

normales_degree_days_df <- bind_rows(dd_normals_monthly, dd_normals_quarterly, dd_normals_weekly, dd_normals_historical) %>%
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>%
  arrange(x, y, freq, month, quarter, week) %>%
  dplyr::select(x, y, reference_period, freq, quarter, month, week, everything())

# --- Growing-season degree-day normals (one row per x, y), all three window definitions ---
last_doy_ref <- degree_day_exposure_ref[, .(last_doy = max(doy)), by = .(x, y, year)]
df_gs_dd <- degree_day_exposure_ref %>%
  left_join(gs_windows, by = c("x", "y", "year")) %>%
  left_join(last_doy_ref, by = c("x", "y", "year")) %>%
  mutate(gs_etccdi_end_doy = if_else(is.na(gs_etccdi_end_doy), last_doy, gs_etccdi_end_doy)) %>%
  setDT()

# Sum bin-hours within a DOY window per cell-year, average across reference
# years, then run BOTH the DD threshold sweep and the days-above-threshold
# sweep (fraction-of-day, same bin architecture), prefixing columns for this
# window. Applied to all 5 growing-season window definitions.
gs_dd_normals <- function(data, start_col, end_col, require_start_notna, prefix) {
  d <- data
  if (require_start_notna) d <- d[!is.na(get(start_col))]
  d <- d[doy >= get(start_col) & doy <= get(end_col)]
  yearly <- d[, lapply(.SD, sum), by = .(x, y, year), .SDcols = bin_cols]
  avg    <- yearly[, lapply(.SD, mean), by = .(x, y), .SDcols = bin_cols]
  out_dd    <- degree_days_from_bins_dt(avg, by = c("x", "y"))
  out_days  <- days_above_from_bins_dt(avg, by = c("x", "y"))
  out <- out_dd[out_days, on = .(x, y)]
  setnames(out, setdiff(names(out), c("x", "y")), paste0(prefix, "_", setdiff(names(out), c("x", "y"))))
  out
}

gs_mar_oct_dd <- gs_dd_normals(df_gs_dd, "gs_mar_oct_start_doy", "gs_mar_oct_end_doy", FALSE, "gs_mar_oct")
gs_apr_oct_dd <- gs_dd_normals(df_gs_dd, "gs_apr_oct_start_doy", "gs_apr_oct_end_doy", FALSE, "gs_apr_oct")
gs_mar_aug_dd <- gs_dd_normals(df_gs_dd, "gs_mar_aug_start_doy", "gs_mar_aug_end_doy", FALSE, "gs_mar_aug")
gs_apr_sep_dd <- gs_dd_normals(df_gs_dd, "gs_apr_sep_start_doy", "gs_apr_sep_end_doy", FALSE, "gs_apr_sep")
gs_etccdi_dd  <- gs_dd_normals(df_gs_dd, "gs_etccdi_start_doy",  "gs_etccdi_end_doy",  TRUE,  "gs_etccdi")

gs_degree_days_normals_df <- gs_mar_oct_dd %>%
  left_join(gs_apr_oct_dd, by = c("x", "y")) %>%
  left_join(gs_mar_aug_dd, by = c("x", "y")) %>%
  left_join(gs_apr_sep_dd, by = c("x", "y")) %>%
  left_join(gs_etccdi_dd, by = c("x", "y")) %>%
  mutate(reference_period = paste(year(start_date), year(end_date), sep = "_")) %>%
  arrange(x, y) %>%
  dplyr::select(x, y, reference_period, everything())

# Keep this block's outputs, free its working tables
block_out[[b]] <- list(
  gs_windows    = gs_windows,
  percentiles   = rolling_temperature_percentiles_df,
  temperature   = normales_temperature_df,
  precipitation = normales_precipitation_df,
  gs_temperature   = gs_temperature_normals_df,
  gs_precipitation = gs_precipitation_normals_df,
  degree_days      = normales_degree_days_df,
  gs_degree_days   = gs_degree_days_normals_df
)
rm(raw_block, block_cells, degree_day_exposure_ref, df_gs_dd, gs_windows,
   climate_normals_temperature, climate_normals_precipitation,
   all_rolling, all_normals, all_gs_temp); gc()

}
#===============================================================================
# ---- END of the loop over blocks of cells ------------------------------------
#===============================================================================
rm(raw_daily); gc()

# Bind the blocks (in block order = (x, y) order, see `cells` above)
bind_blocks <- function(name) bind_rows(lapply(block_out, `[[`, name))
gs_windows                         <- bind_blocks("gs_windows")
rolling_temperature_percentiles_df <- bind_blocks("percentiles")
normales_temperature_df            <- bind_blocks("temperature")
normales_precipitation_df          <- bind_blocks("precipitation")
gs_temperature_normals_df          <- bind_blocks("gs_temperature")
gs_precipitation_normals_df        <- bind_blocks("gs_precipitation")
normales_degree_days_df            <- bind_blocks("degree_days")
gs_degree_days_normals_df          <- bind_blocks("gs_degree_days")
rm(block_out); gc()

#===============================================================================
# 3) Save historical weather ------
#===============================================================================

# Growing season windows (all cells; per-block copies were written to a temp folder)
saveRDS(
  gs_windows,
  file = here(
    dir$prepared,
    paste0("growing_season_windows_", year(start_date), "_", year(end_date), ".rds")
  )
)

saveRDS(
  rolling_temperature_percentiles_df,
  file = here(
    dir$prepared, 
    paste("climate_normales_temperature_percentiles_", 
          year(start_date),
          "_",
          year(end_date),
          ".rds", sep = ""
          )
  )
)
saveRDS(
  normales_temperature_df,
  file = here(
    dir$prepared, 
    paste("climate_normales_temperature_",
          year(start_date),
          "_",
          year(end_date),
          ".rds", sep = ""
          )
    )
)
saveRDS(
  normales_precipitation_df,
  file = here(
    dir$prepared, 
    paste("climate_normales_precipitation_",
          year(start_date),
          "_",
          year(end_date),
          ".rds", sep = ""
          )
    )
)

# Growing season temperature normals (one row per x, y, statistic)
saveRDS(
  gs_temperature_normals_df,
  file = here(
    dir$prepared,
    paste0("climate_normales_gs_temperature_", year(start_date), "_", year(end_date), ".rds")
  )
)

# Growing season precipitation normals (one row per x, y)
saveRDS(
  gs_precipitation_normals_df,
  file = here(
    dir$prepared,
    paste0("climate_normales_gs_precipitation_", year(start_date), "_", year(end_date), ".rds")
  )
)

# Degree-day exposure normals (monthly / quarterly / historical)
saveRDS(
  normales_degree_days_df,
  file = here(
    dir$prepared,
    paste0("climate_normales_degree_days_", year(start_date), "_", year(end_date), ".rds")
  )
)

# Growing season degree-day exposure normals (one row per x, y)
saveRDS(
  gs_degree_days_normals_df,
  file = here(
    dir$prepared,
    paste0("climate_normales_gs_degree_days_", year(start_date), "_", year(end_date), ".rds")
  )
)

# Some plots to check
# date_sample <- normales_precipitation_df |> 
#   filter(freq == "monthly") |> 
#   group_by(month) |> 
#   slice(1) |> 
#   ungroup() |> 
#   slice_sample(n= 10) 
# 
# df_xy_sample <- normales_precipitation_df  |> 
#   filter(freq == "monthly") |> 
#   # filter(statistic == "daily_maximum") |> 
#   arrange(month, x, y)
# 
# xy_sample <- normales_precipitation_df |> 
#   group_by(x,y) |> 
#   slice(1) |> 
#   ungroup() |> 
#   slice_sample(n= 10) |> 
#   dplyr::select(x,y) |> 
#   mutate(loc = paste0(x,"; ",y))
# 
# df_date_sample <-  normales_precipitation_df |> 
#   # filter(statistic == "daily_minimum") |> 
#   mutate(loc = paste0(x,"; ",y)) |> 
#   filter(loc %in% xy_sample$loc) |> 
#   mutate(monthday = as.numeric(month)) |> 
#   arrange(loc, month) 
# 
# plot_ts <- ggplot(data = df_date_sample,
#                   mapping = aes(x = month, y = avg_total_precip_wet_days,colour = loc)) +
#   geom_line() +
#   geom_point() +
#   coord_cartesian(ylim = c(0,200))
# 
# plot_map <- ggplot(data = df_xy_sample,
#                    mapping = aes(x = x, y = y, fill = avg_total_precip_wet_days)) +
#   geom_raster() +                 # assumes a regular grid; use geom_tile() if slightly irregular
#   coord_quickmap() +               # or coord_sf() if you're overlaying sf boundaries
#   scale_fill_viridis_c(na.value = "transparent") +
#   theme_minimal() +
#   labs(x = NULL, y = NULL, fill = "Value") +
#   facet_wrap(~ month)
