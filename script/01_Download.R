#===============================================================================
# Description: Download Copernicus weather data using ecmwfr package
#===============================================================================

# Clean memory 
rm(list=ls())
gc()

# Load package
if (!require("pacman")) install.packages("pacman")
pacman::p_load(ecmwfr, tidyverse, dplyr, terra, maps, here, ncdf4, raster, climate, devtools, lubridate,
               sf, sp, rnaturalearth, Matrix)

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

# set keyring options to allow function to work on remote
options(keyring_backend = "env")

# Execute script "00_Functions.R" to load functions
source(here(dir$script, "00_Functions.R"))

#===============================================================================
# 1) Set API key ------
#===============================================================================

# 1. Register to ECMWF to get an account and be able to request the API: https://www.ecmwf.int/

# 2. Get your API key: https://cds.climate.copernicus.eu/how-to-api

# Each person running this script sets their OWN key in their local .Renviron (gitignored,
# never committed) as CDS_API_KEY=... — see .Renviron.example at the repo root.
cds_api_key <- Sys.getenv("CDS_API_KEY")
if (!nzchar(cds_api_key)) {
  stop(
    "CDS_API_KEY is not set. Add it to your local .Renviron (see .Renviron.example) ",
    "with your own key from https://cds.climate.copernicus.eu/how-to-api"
  )
}

#===============================================================================
# 2) Download weather data ------
#===============================================================================

# Migrated to ERA5-Land (2026-09-04, see quality_reports/plans/ancient-fluttering-cray.md):
# daily_mean dropped (a future task will derive degree-days via sinusoidal interpolation
# between tmin/tmax instead of a downloaded daily mean -- 02_WeatherNormals.R and
# 03_Time_Aggreg.R still expect daily_mean today and are left unreworked for now, tracked
# as a deferred follow-up in that plan). total_precipitation moves to its own call below
# since derived-era5-land-daily-statistics excludes accumulated variables entirely.
params <- tribble(
  ~variable,        ~statistic,
  "2m_temperature", "daily_minimum",
  "2m_temperature", "daily_maximum"
)

# TEMP: one full calendar year (2023) only, not the eventual 1960-2025 backfill --
# the full backfill is deferred to a remote-server run once 02-05 are reworked off
# daily_mean (see quality_reports/plans/ancient-fluttering-cray.md, "Scope of this
# run"). Restore to "1960-01-01" / "2025-12-31" before that remote run.
start_date <- "2023-01-01"
end_date <- "2023-12-31"
output_dir <- dir$source

# Temperature: tmin/tmax from derived-era5-land-daily-statistics
params |>
  purrr::pwalk(~ download_era5_ecmwfr(
    variable = ..1,
    statistic = ..2,
    start_date = start_date,
    end_date = end_date,
    output_dir = output_dir,
    key = cds_api_key
  ))

# Precipitation: total_precipitation from the raw hourly reanalysis-era5-land dataset
# (see 00_Functions.R for why this needs its own request shape)
download_era5_land_precip_daily(
  start_date = start_date,
  end_date = end_date,
  output_dir = output_dir,
  key = cds_api_key
)


#===============================================================================
# 3) Download Land-Sea Mask ------
#===============================================================================

# Go to Climate Data Store (CDS) to download the Land-Sea Mask manually (not working with ecmwfr package)



