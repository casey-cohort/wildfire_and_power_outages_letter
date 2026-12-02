# Identify whether counties experienced power outages in 2018 - 2024
#
# A county experiences a power outage when either 5000+ customers or
# 1% of the estimated total customers in a county report outage
# for 8 hours or more.
#
# Only annual, statewide totals of customers were provided, and only
# through 2024. We therefore used the ACS to estimate the percentage
# of each state's households were in each county (annually), and assigned
# the statewide number of electric customers accordingly. FUTURE: When no
# statewide total was reported (after 2024), we carried forward the
# previous year's total. When no census estimates were available in
# 2025, we carried forward 2024's census data.
#
# Outage intervals are assigned to calendar dates using the county's
# centroid time zone. Timestamps remain instants; with_tz() changes their
# displayed/local representation without changing the underlying instant.

options(scipen = 999)
if (!require("pacman", quietly = TRUE)) {
  install.packages("pacman")
}
pacman::p_load(tidyverse, dbplyr, here, lubridate, slider, data.table, fs, arrow, tidycensus, sf, dtplyr)

if (Sys.getenv("CENSUS_API_KEY") == "") {
  stop("Install a Census API Key with tidycensus (https://walker-data.com/tidycensus/reference/census_api_key.html).")
}

dir_create(here("data/processed"))

county_sf <- list(
  `2018` = read_sf(here("data/raw/county/county_2018.geojson")),
  `2019` = read_sf(here("data/raw/county/county_2019.geojson")),
  `2020` = read_sf(here("data/raw/county/county_2020.geojson")),
  `2021` = read_sf(here("data/raw/county/county_2021.geojson")),
  `2022` = read_sf(here("data/raw/county/county_2021.geojson")), # Use 2021 for subsequent years; other datasets retain CT's former counties.
  `2023` = read_sf(here("data/raw/county/county_2021.geojson")),
  `2024` = read_sf(here("data/raw/county/county_2021.geojson"))
) %>%
  map(~ select(.x, county_fips = GEOID)) %>%
  map(~ filter(.x, !(substr(county_fips, 1, 2) %in% c("02", "15", "72", "78")))) %>% # no AK, HI, PR, or VI
  st_drop_geometry()

county_days <- map2(
  county_sf,
  2018:2024,
  ~ expand_grid(
    threshold = c("1%", "5%", "10%"),
    county_fips = .x$county_fips,
    day = seq.Date(ymd(paste(.y, "01", "01")), ymd(paste(.y, "12", "31")), by = "days")
  )
) %>%
  bind_rows()

fips_codes <- tidycensus::fips_codes %>%
  transmute(county_fips = paste0(state_code, county_code), state, county)

annual_cov <- fread(here("data/raw/eagle-i/coverage_history.csv")) %>%
  transmute(
    year = lubridate::year(mdy(year)),
    state,
    total_customers
  ) %>%
  left_join(
    fips_codes %>%
      transmute(
        state_fips = substr(county_fips, 1, 2),
        state
      ) %>%
      distinct(),
    by = "state"
  )

# Carry forward the latest available state customer total for 2023-2024.
annual_cov <- annual_cov %>%
  select(state, state_fips) %>%
  distinct() %>%
  cross_join(tibble(year = 2023:2024)) %>%
  bind_rows(annual_cov) %>%
  group_by(state_fips) %>%
  arrange(year) %>%
  fill(total_customers) %>%
  ungroup()

eaglei_annual_files <- dir_ls(here("data/raw/eagle-i"), glob = "*eaglei_outages*csv")
eaglei_annual_files <- eaglei_annual_files[
  which(between(as.numeric(str_extract(eaglei_annual_files, "[0-9]{4}")), 2018, 2024))
]

eaglei <- map(
  eaglei_annual_files,
  function(eaglei_annual_file) {
    message(eaglei_annual_file)
    outage_year <- as.numeric(str_extract(eaglei_annual_file, "[0-9]{4}"))

    county_households <- suppressMessages(
      get_acs(
        geography = "county",
        variables = "B11001_001",
        year = pmin(2024, outage_year) # Use 2024 ACS estimates since 2025 was not yet available.
      )
    ) %>%
      transmute(
        fips_code = GEOID,
        state_fips = substr(fips_code, 1, 2),
        year = outage_year,
        estimate,
        moe
      ) %>%
      left_join(annual_cov, by = c("state_fips", "year")) %>%
      group_by(state_fips) %>%
      mutate(
        pct_state_households = estimate / sum(estimate),
        est_total_customers = round(total_customers * pct_state_households)
      ) %>%
      ungroup() %>%
      select(fips_code, est_total_customers)

    tz_lookup <- read_csv(
      here(file.path("data/processed", paste0("tz_lookup_", pmin(2021, outage_year), ".csv"))), # freeze at tz <-> county xwalk at 2021 to work around CT's county swap
      col_types = cols(
        fips_code = col_character(),
        tzid = col_character()
      ),
      show_col_types = FALSE
    )

    eaglei <- read_csv(eaglei_annual_file, show_col_types = FALSE) %>%
      mutate(fips_code = str_pad(fips_code, width = 5, pad = "0")) %>%
      left_join(county_households, by = join_by(fips_code)) %>%
      left_join(tz_lookup, by = join_by(fips_code))
    eaglei[eaglei$county == 'Valdez-Cordova', 'tzid'] <-  "America/Anchorage" # some files used defunct Valdez-Cordova borough
    missing_tz <- sum(is.na(eaglei$tzid))
    if (missing_tz > 0) {
      stop("Missing county time-zone matches in ", outage_year, ": ", missing_tz, " rows.")
    }

    if ("sum" %in% names(eaglei)) {
      eaglei <- rename(eaglei, customers_out = sum) # Fix inconsistent naming.
    }

    # Identify threshold-exceeding outage hours using county-local clock time.
    # This retains the original threshold definitions and daily 8-hour rule.
    eaglei <- eaglei %>%
      select(-matches("^total_customers$")) %>% # This only appears sometimes.
      filter(complete.cases(.)) %>%
      group_by(tzid) %>%
      mutate(
        `1%` = (customers_out / est_total_customers) > .01 | customers_out >= 5000,
        `5%` = (customers_out / est_total_customers) > .05 | customers_out >= 5000,
        `10%` = (customers_out / est_total_customers) > .10 | customers_out >= 5000,
        local_start_time = with_tz(run_start_time, first(tzid)),
        hour = round_date(local_start_time, unit = "hour"),
        day = as.Date(hour, tz = first(tzid)),
        fips_code = str_pad(fips_code, 5, pad = "0")
      ) %>%
      ungroup() %>%
      pivot_longer(cols = matches("%"), names_to = "threshold", values_to = "outage_on") %>%
      group_by(threshold, fips_code, day, hour) %>%
      summarize(outage_on = max(outage_on), .groups = "drop") %>%
      arrange(fips_code, threshold, day, hour) %>%
      group_by(fips_code, threshold, year = lubridate::year(day))

    write_dataset(
      eaglei,
      here("data/processed/eaglei-binned/"),
      existing_data_behavior = "delete_matching"
    )
  }
)

# Group by county-local day and identify 8 consecutive threshold-exceeding hours.
eaglei <- open_dataset(here("data/processed/eaglei-binned/")) %>%
  distinct() %>%
  collect() %>%
  arrange(fips_code, threshold, day, hour)

eaglei <- setDT(eaglei)
eaglei <- eaglei[, .(
  outage_8hr = slide_lgl(outage_on, ~ all(.x == 1), .before = 7, .complete = TRUE)
), by = .(fips_code, threshold, day)]
eaglei_summary <- eaglei[, .(
  outage = ifelse(all(is.na(outage_8hr)), 0L, max(outage_8hr, na.rm = TRUE))
), by = .(fips_code, threshold, day)]

setnames(eaglei_summary, "fips_code", "county_fips")
eaglei_summary[, county_fips := str_pad(county_fips, 5, pad = "0")]

eaglei <- left_join(eaglei_summary, fips_codes, by = "county_fips") %>%
  select(-c(state, county)) %>%
  mutate(outage = as.logical(outage))

eaglei <- left_join(county_days, eaglei, by = c("threshold", "county_fips", "day")) %>%
  complete(fill = list(outage = FALSE))

write_parquet(eaglei, here("data/processed/eagle-i.parquet"))
