#===============================================================================
# Description: Join the spatially aggregated temperature and precipitation
# outputs (data/final/, written by 04_Spat_Aggreg.R) into one wide table per
# spatial level x frequency: one row per spatial unit x period, temperature
# statistics spread into prefixed columns (tmin_*, tmax_*, tmean_*) and
# precipitation joined alongside. Weekly tables (ISO 8601 weeks, identified by
# year = ISO year, week, and week_start = Monday) are directly mergeable with
# weekly price data on (unit_id, week_start).
#===============================================================================

# Clean memory
rm(list=ls())
gc()

# Load packages
if (!require("pacman")) install.packages("pacman")
pacman::p_load(tidyverse, dplyr, here, lubridate, data.table, arrow)

# List directories
# dir$root resolves via ERA5_PROJECT_ROOT if set, otherwise via here::here()
# (same convention as stages 01-04).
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

# Folder for the joined wide tables -- defined AFTER sourcing 00_Functions.R,
# which rebuilds the `dir` list and would drop it
dir$wide <- here(dir$final, "wide")
dir.create(dir$wide, recursive = TRUE, showWarnings = FALSE)

#===============================================================================
# 1) Periods and levels to join (must match the files written by 04) ------
#===============================================================================

start_year <- "1970"
end_year <- "2025"
start_reference_year <- "1971"
end_reference_year <- "2000"

spatial_levels <- c("communes", "codes_postaux", "pra", "ra")
frequencies <- c("yearly", "quarterly", "monthly", "weekly")

#===============================================================================
# 2) Join temperature + precipitation for every level x frequency ------
#===============================================================================

for (lvl in spatial_levels) {
  for (fr in frequencies) {
    join_spatial_outputs(
      dir_final            = dir$final,
      dir_out              = dir$wide,
      spatial_level        = lvl,
      freq_label           = fr,
      start_year           = start_year,
      end_year             = end_year,
      start_reference_year = start_reference_year,
      end_reference_year   = end_reference_year
    )
  }
}
