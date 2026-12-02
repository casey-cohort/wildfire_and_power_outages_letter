options(scipen = 999)
if (!require("pacman", quietly = TRUE)) {
  install.packages("pacman", repos = "https://cloud.r-project.org")
}
pacman::p_load(tidyverse, here, fs, sf)

tz_current <- read_sf(here("data/raw/timezones-now.geojson"))
county_files <- dir_ls(here("data/raw/county"), glob = "*.geojson")
dir_create(here("data/processed"))

for (county_file in county_files) {
  year <- str_extract(basename(county_file), "\\d{4}")
  county_sf <- read_sf(county_file)

  lookup <- st_centroid(county_sf, of_largest_polygon = TRUE) |>
    st_transform(st_crs(tz_current)) |>
    st_join(tz_current, join = st_nearest_feature) |>
    st_drop_geometry() |>
    transmute(
      fips_code = as.character(GEOID),
      tzid
    )

  write_csv(
    lookup,
    here(file.path("data/processed", paste0("tz_lookup_", year, ".csv")))
  )
}
