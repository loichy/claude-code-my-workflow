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
start_date <- ymd("2023-01-01")
end_date <- ymd("2023-12-31")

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
# 2) Combine all ncdf files in a dataframe to get all daily observations 
# in a single object and then compute monthly, quarterly and yearly aggregates
# for temperature and precipitation ------
#===============================================================================

# Loop for each row in params
weather_list <- params %>%
  # filter(variable %in% c("total_precipitation")) %>% 
  mutate(
    output = map2(variable, statistic, ~{
      # 1) Process ERA5 files
      df_weather <- process_era5_files(
        source_dir = dir$source,
        variable = .x,
        statistic = .y,
        start_date = start_date,
        end_date = end_date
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
# 3) Map average of weather variables over quarter for France on a given year---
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
print(p_temp)
ggsave(here(dir$output,"cartes_trimestrielles_temperature.pdf"), p_temp,
       width = 9, height = 7, device = cairo_pdf)

# ---- 4. Precipitations (cumul journalier moyen, par trimestre) --------------
p_precip <- plot_quarterly_map(
  precipitation_df,
  value_col  = "total_precipitation_daily_sum",
  legend_lab = "Precipitations\nmoyennes (mm/j)"
)
print(p_precip)
ggsave(here(dir$output,"cartes_trimestrielles_precipitations.pdf"), p_precip,
       width = 9, height = 4.5, device = cairo_pdf)

#===============================================================================
# 4) Time series of daily observations of weather variable for a single cell over one year---
#===============================================================================

# ---- 0. Coordonnees de la station de reference -------------------------------
station_lon <- 2.337   # Paris-Montsouris
station_lat <- 48.821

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

print(p_ts)
ggsave(here(dir$output,"serie_montsouris_temperature.pdf"), p_ts,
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

print(p_prec)
ggsave(here(dir$output,"serie_montsouris_precipitation.pdf"), p_prec,
       width = 10, height = 5, device = cairo_pdf)


#===============================================================================
# 5) Time series of daily observations of weather variable for a single cell over one month---
#===============================================================================


target_year  <- 2023
target_month <- 7          # juillet ; changer pour un autre mois
station_lon  <- 2.337      # Paris-Montsouris
station_lat  <- 48.821

mois_labels <- c("janvier", "fevrier", "mars", "avril", "mai", "juin",
                 "juillet", "aout", "septembre", "octobre", "novembre",
                 "decembre")
mois_nom <- mois_labels[target_month]

# ---- 1. Cellule de grille la plus proche (identique au script 02) -----------
nearest_cell <- temperature_df |>
  distinct(x, y) |>
  mutate(dist = sqrt((x - station_lon)^2 + (y - station_lat)^2)) |>
  slice_min(dist, n = 1)

# ---- 2. Temperature : min/max journaliers du mois, valeurs annotees ---------
temp_month <- temperature_df |>
  semi_join(nearest_cell, by = c("x", "y")) |>
  filter(year == target_year, month == target_month) |>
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
    title    = paste0("Temperatures journalieres - ", mois_nom, " ", target_year),
    subtitle = paste0("Cellule la plus proche de Paris-Montsouris (x = ",
                      nearest_cell$x, ", y = ", nearest_cell$y, ")"),
    x = paste0("Jour de ", mois_nom), y = "Temperature (\u00b0C)"
  ) +
  theme_minimal(base_size = 11) +
  theme(legend.position = "top")

print(p_temp_month)
ggsave(here(dir$output,paste0("zoom_", mois_nom, "_temperature.pdf")), p_temp_month,
       width = 11, height = 5, device = cairo_pdf)

# ---- 3. Precipitations : cumul journalier du mois, valeurs annotees ---------
precip_month <- precipitation_df |>
  semi_join(nearest_cell, by = c("x", "y")) |>
  filter(year == target_year, month == target_month)

p_precip_month <- ggplot(precip_month,
                         aes(x = day, y = total_precipitation_daily_sum)) +
  geom_col(fill = "#2c7bb6", width = 0.7) +
  geom_text(aes(label = round(total_precipitation_daily_sum, 1)),
            vjust = -0.4, size = 2.6) +
  scale_x_continuous(breaks = 1:n_days, limits = c(0.5, n_days + 0.5),
                     expand = expansion(mult = 0.02)) +
  labs(
    title    = paste0("Precipitations journalieres - ", mois_nom, " ", target_year),
    subtitle = paste0("Cellule la plus proche de Paris-Montsouris (x = ",
                      nearest_cell$x, ", y = ", nearest_cell$y, ")"),
    x = paste0("Jour de ", mois_nom), y = "Precipitations (mm)"
  ) +
  theme_minimal(base_size = 11)

print(p_precip_month)
ggsave(here(dir$output,paste0("zoom_", mois_nom, "_precipitations.pdf")), p_precip_month,
       width = 11, height = 5, device = cairo_pdf)

#===============================================================================
# 6) Table for aggregated precipitations over a given year for 10 cells close to ten weather stations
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

print(precip_stations_france, n = Inf)
