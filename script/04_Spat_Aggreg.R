#===============================================================================
# Description: (De)-aggregate weather data at a communal level using France'  
# official communal shapefile
#===============================================================================

# Clean memory 
rm(list=ls())
gc()

# Load package
if (!require("pacman")) install.packages("pacman")
pacman::p_load(ecmwfr, tidyverse, dplyr, terra, maps, here, ncdf4, raster, climate, devtools, lubridate,
               sf, sp, rnaturalearth, Matrix, readr, zoo, gstat)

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

#===============================================================================
# 1) Spatial units to aggregate to ------
#
# One row per spatial level: which shapefile to read (from dir$sf), which
# column holds the unique unit id and which holds a human-readable label
# (NA if none), and which method to use -- "idw" (4-nearest-neighbor inverse-
# distance weighting from polygon centroids, for units smaller than a grid
# cell) or "area_weighted" (exactextractr coverage-fraction intersection, for
# units spanning many grid cells). Overseas-territory exclusions (PRA, RA)
# are handled inside spatial_agg_era5() itself, keyed by `level`.
#===============================================================================

spatial_units <- tribble(
  ~level,          ~shapefile,           ~id_col,      ~label_col,     ~method,
  "communes",      "communes.shp",       "insee",      "nom",          "idw",
  "codes_postaux", "codes_postaux.shp",  "ID_Num",     "postal_cod",   "area_weighted",
  "pra",           "pra.shp",            "code_insee", "name_insee",   "area_weighted",
  "ra",            "ra.shp",             "name_insee", NA_character_,  "area_weighted"
)

#===============================================================================
# 2) Aggregate at every spatial level ------
#===============================================================================

# Function for spatial aggregation from "00_Functions.R" -- one call per
# spatial level, each writing era5_..._<level>_<freq>_....rds to dir$final
for (lvl in spatial_units$level) {
  spatial_agg_era5(
    source_dir = dir$prepared,
    start_year = "2023",
    end_year = "2024",
    start_reference_year = "2023",
    end_reference_year = "2024",
    spatial_level = lvl,
    spatial_units = spatial_units
  )
}


