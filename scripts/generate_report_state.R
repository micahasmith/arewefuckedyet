args <- commandArgs(trailingOnly = TRUE)

parse_args <- function(values) {
  parsed <- list(
    data = "reports/data/modeling_dataset.csv",
    metadata = "reports/data/modeling_metadata.json",
    output = "reports/state/report_state.json",
    horizon_days = "90"
  )
  i <- 1
  while (i <= length(values)) {
    key <- values[[i]]
    if (i == length(values)) stop(sprintf("Missing value for argument %s", key), call. = FALSE)
    value <- values[[i + 1]]
    if (key == "--data") parsed$data <- value
    if (key == "--metadata") parsed$metadata <- value
    if (key == "--output") parsed$output <- value
    if (key == "--horizon-days") parsed$horizon_days <- value
    i <- i + 2
  }
  parsed
}

ensure_package <- function(pkg) {
  if (!requireNamespace(pkg, quietly = TRUE)) {
    install.packages(pkg, repos = "https://cloud.r-project.org")
  }
}

required_packages <- c("prophet", "dplyr", "tidyr", "readr", "jsonlite", "tibble")
invisible(lapply(required_packages, ensure_package))

options <- parse_args(args)
output_dir <- dirname(options$output)
if (!dir.exists(output_dir)) dir.create(output_dir, recursive = TRUE, showWarnings = FALSE)

library(prophet)
library(dplyr)
library(tidyr)
library(readr)
library(jsonlite)
library(tibble)

raw <- read_csv(normalizePath(options$data, mustWork = TRUE), show_col_types = FALSE)
raw$date <- as.Date(raw$date)
meta <- fromJSON(normalizePath(options$metadata, mustWork = TRUE), simplifyVector = TRUE)
horizon_days <- as.integer(options$horizon_days)
report_stamp <- format(Sys.time(), "%Y%m%d_%H%M%S")
header_label <- paste0("arewefuckedyet_micah_", report_stamp)
latest_row <- raw %>% filter(date == max(date))
aaa_snapshot <- meta$aaa_snapshot

fit_single_signal <- function(data, target, horizon_days) {
  train <- data %>%
    transmute(ds = date, y = .data[[target]]) %>%
    filter(!is.na(y))
  model <- prophet(
    train,
    yearly.seasonality = TRUE,
    weekly.seasonality = TRUE,
    daily.seasonality = FALSE,
    changepoint.prior.scale = 0.15
  )
  future <- make_future_dataframe(model, periods = horizon_days, freq = "day")
  forecast <- predict(model, future)
  list(train = train, forecast = forecast)
}

fit_single_signal_windowed <- function(data, target, horizon_days, mode) {
  windowed <- data
  max_date <- max(data$date, na.rm = TRUE)
  if (mode == "last_12m") {
    windowed <- data %>% filter(date >= max_date - 365)
  } else if (mode == "ytd_2026") {
    windowed <- data %>% filter(format(date, "%Y") == "2026")
  } else {
    stop(sprintf("Unsupported mode: %s", mode), call. = FALSE)
  }
  fit_single_signal(windowed, target, horizon_days)
}

forecast_regressor <- function(data, target, horizon_days) {
  result <- fit_single_signal(data, target, horizon_days)
  result$forecast %>% select(ds, yhat) %>% rename(!!target := yhat)
}

fit_mixed_signal <- function(data, target, regressors, horizon_days) {
  train <- data %>%
    select(date, all_of(c(target, regressors))) %>%
    rename(ds = date, y = all_of(target)) %>%
    tidyr::drop_na()

  model <- prophet(
    yearly.seasonality = TRUE,
    weekly.seasonality = TRUE,
    daily.seasonality = FALSE,
    changepoint.prior.scale = 0.2
  )
  for (reg in regressors) model <- add_regressor(model, reg, standardize = TRUE)
  model <- fit.prophet(model, train)

  regressor_future <- Reduce(
    function(left, right) full_join(left, right, by = "ds"),
    lapply(regressors, function(reg) forecast_regressor(data, reg, horizon_days))
  )
  history <- train %>% select(-y)
  future <- bind_rows(history, regressor_future %>% filter(ds > max(history$ds))) %>% arrange(ds)
  forecast <- predict(model, future)
  list(train = train, forecast = forecast)
}

fit_mixed_signal_windowed <- function(data, target, regressors, horizon_days, mode) {
  windowed <- data
  max_date <- max(data$date, na.rm = TRUE)
  if (mode == "last_12m") {
    windowed <- data %>% filter(date >= max_date - 365)
  } else if (mode == "ytd_2026") {
    windowed <- data %>% filter(format(date, "%Y") == "2026")
  } else {
    stop(sprintf("Unsupported mode: %s", mode), call. = FALSE)
  }
  fit_mixed_signal(windowed, target, regressors, horizon_days)
}

forecast_snapshot_table <- function(result, signal_label, horizon_days, mode_label) {
  history_end <- max(result$train$ds)
  future <- result$forecast %>% filter(ds > history_end) %>% arrange(ds)
  target_days <- c(30, 60, 90)
  target_days <- target_days[target_days <= horizon_days]
  bind_rows(lapply(target_days, function(day_n) {
    row <- future %>% slice(min(day_n, n()))
    tibble(
      Signal = signal_label,
      Model = mode_label,
      Horizon = paste0(day_n, "d"),
      Date = as.character(row$ds),
      Forecast = round(row$yhat, 2),
      Low = round(row$yhat_lower, 2),
      High = round(row$yhat_upper, 2)
    )
  }))
}

window_prediction_bundle <- function(data, target, signal_label, horizon_days) {
  last_12m_result <- fit_single_signal_windowed(data, target, horizon_days, "last_12m")
  ytd_2026_result <- fit_single_signal_windowed(data, target, horizon_days, "ytd_2026")
  list(
    last_12m = forecast_snapshot_table(last_12m_result, signal_label, horizon_days, "Last-12-month model"),
    ytd_2026 = forecast_snapshot_table(ytd_2026_result, signal_label, horizon_days, "2026-only model")
  )
}

window_prediction_bundle_mixed <- function(data, target, regressors, signal_label, horizon_days) {
  last_12m_result <- fit_mixed_signal_windowed(data, target, regressors, horizon_days, "last_12m")
  ytd_2026_result <- fit_mixed_signal_windowed(data, target, regressors, horizon_days, "ytd_2026")
  list(
    last_12m = forecast_snapshot_table(last_12m_result, signal_label, horizon_days, "Last-12-month model"),
    ytd_2026 = forecast_snapshot_table(ytd_2026_result, signal_label, horizon_days, "2026-only model")
  )
}

history_snapshot_table <- function(data, columns) {
  data %>%
    select(all_of(columns)) %>%
    tail(10) %>%
    mutate(across(where(is.numeric), ~ round(.x, 2)))
}

make_prophet_plot_state <- function(result, title, subtitle, y_label) {
  history <- result$train %>% transmute(ds = as.character(ds), actual = y)
  forecast <- result$forecast %>% transmute(
    ds = as.character(ds),
    yhat, yhat_lower, yhat_upper, trend
  )
  history_dates <- as.Date(history$ds)
  forecast_dates <- as.Date(forecast$ds)
  history_end <- max(history_dates)
  display_start <- history_end - 365
  forecast_end <- history_end + horizon_days
  forecast_3m_end <- history_end + 90

  history_last_12m <- history[history_dates >= display_start, , drop = FALSE]
  trend_last_12m <- forecast[
    forecast_dates >= display_start & forecast_dates <= history_end,
    c("ds", "trend"),
    drop = FALSE
  ]
  trend_2026 <- forecast[
    format(forecast_dates, "%Y") == "2026",
    c("ds", "trend"),
    drop = FALSE
  ]
  forecast_next_3m <- forecast[
    forecast_dates > history_end & forecast_dates <= forecast_3m_end,
    ,
    drop = FALSE
  ]
  forecast_display <- forecast[
    forecast_dates >= display_start & forecast_dates <= forecast_end,
    ,
    drop = FALSE
  ]

  list(
    kind = "prophet",
    title = title,
    subtitle = subtitle,
    y_label = y_label,
    history = history,
    forecast = forecast,
    history_last_12m = history_last_12m,
    trend_last_12m = trend_last_12m,
    trend_2026 = trend_2026,
    forecast_next_3m = forecast_next_3m,
    forecast_display = forecast_display
  )
}

make_indexed_plot_state <- function(data, columns, labels, colors, title, subtitle) {
  frame <- data %>%
    select(date, all_of(columns)) %>%
    filter(date >= max(date) - 365) %>%
    pivot_longer(-date, names_to = "series", values_to = "value") %>%
    group_by(series) %>%
    mutate(indexed = value / first(value) * 100) %>%
    ungroup() %>%
    transmute(date = as.character(date), series, indexed)
  list(
    kind = "indexed",
    title = title,
    subtitle = subtitle,
    y_label = "Index = 100",
    frame = frame,
    labels = labels,
    colors = colors
  )
}

to_rows <- function(df) jsonlite::fromJSON(jsonlite::toJSON(df, dataframe = "rows", auto_unbox = TRUE))

brent_single <- fit_single_signal(raw, "brent_close", horizon_days)
hormuz_single <- fit_single_signal(raw, "hormuz_capacity_tanker", horizon_days)
stress_single <- fit_single_signal(raw, "stress_index", horizon_days)
diesel_single <- fit_single_signal(raw, "us_diesel_price", horizon_days)
truth_gap_single <- fit_single_signal(raw, "consumer_truth_gap", horizon_days)

brent_mixed <- fit_mixed_signal(raw, "brent_close", c("wti_close", "vix_close", "dxy_close", "xle_close", "hormuz_capacity_tanker"), horizon_days)
stress_mixed <- fit_mixed_signal(raw, "stress_index", c("brent_close", "brent_wti_spread", "vix_close", "dxy_close", "hormuz_capacity_tanker"), horizon_days)
diesel_mixed <- fit_mixed_signal(raw, "us_diesel_price", c("brent_close", "wti_close", "dxy_close", "vix_close"), horizon_days)

indicator_table <- latest_row %>%
  transmute(
    Date = as.character(date),
    Brent = round(brent_close, 2),
    WTI = round(wti_close, 2),
    VIX = round(vix_close, 2),
    DXY = round(dxy_close, 2),
    XLE = round(xle_close, 2),
    SPY = round(spy_close, 2),
    `Hormuz total capacity` = round(hormuz_capacity_total, 0),
    `Hormuz tanker capacity` = round(hormuz_capacity_tanker, 0),
    `Stress index` = round(stress_index, 1)
  )

aaa_value <- function(x) if (length(x) == 0) NA_real_ else as.numeric(x[[1]])
aaa_table <- tibble(
  Metric = c("AAA regular current", "AAA regular yesterday", "AAA diesel current", "AAA diesel yesterday", "AAA diesel week ago", "AAA diesel month ago", "AAA diesel year ago"),
  Value = c(
    aaa_value(aaa_snapshot$regular_current),
    aaa_value(aaa_snapshot$regular_yesterday),
    aaa_value(aaa_snapshot$diesel_current),
    aaa_value(aaa_snapshot$diesel_yesterday),
    aaa_value(aaa_snapshot$diesel_week_ago),
    aaa_value(aaa_snapshot$diesel_month_ago),
    aaa_value(aaa_snapshot$diesel_year_ago)
  )
) %>% mutate(Value = round(Value, 3))

indicator_history_table <- history_snapshot_table(raw, c("date", "brent_close", "wti_close", "vix_close", "dxy_close", "hormuz_capacity_tanker", "stress_index"))
truth_gap_history_table <- history_snapshot_table(raw, c("date", "brent_close", "us_regular_gas_price", "us_diesel_price", "consumer_truth_gap"))
truth_gap_forecast_table <- forecast_snapshot_table(truth_gap_single, "Consumer truth gap", horizon_days, "Single-signal")
truth_gap_table <- bind_rows(
  truth_gap_history_table %>%
    rename(Date = date, Brent = brent_close, `Retail gasoline` = us_regular_gas_price, `Retail diesel` = us_diesel_price, `Truth gap` = consumer_truth_gap) %>%
    mutate(Date = as.character(Date), Model = "Observed"),
  truth_gap_forecast_table %>%
    transmute(Date, Brent = NA_real_, `Retail gasoline` = NA_real_, `Retail diesel` = NA_real_, `Truth gap` = Forecast, Model = Horizon)
) %>% mutate(across(where(is.numeric), ~ round(.x, 2)))

metric_row <- function(name, single_result, mixed_result = NULL) {
  latest_actual <- tail(single_result$train$y, 1)
  latest_single <- tail(single_result$forecast$yhat, 1)
  latest_mixed <- if (!is.null(mixed_result)) tail(mixed_result$forecast$yhat, 1) else NA_real_
  tibble(Signal = name, Latest = latest_actual, `Single-signal forecast` = latest_single, `Mixed-signal forecast` = latest_mixed)
}

comparison <- bind_rows(
  metric_row("Brent crude", brent_single, brent_mixed),
  metric_row("U.S. diesel retail price", diesel_single, diesel_mixed),
  metric_row("Hormuz tanker capacity", hormuz_single, NULL),
  metric_row("Stress index", stress_single, stress_mixed)
) %>% mutate(across(where(is.numeric), ~ round(.x, 2)))

windowed_predictions <- list(
  single_brent = window_prediction_bundle(raw, "brent_close", "Brent crude", horizon_days),
  single_hormuz = window_prediction_bundle(raw, "hormuz_capacity_tanker", "Hormuz tanker capacity", horizon_days),
  single_stress = window_prediction_bundle(raw, "stress_index", "Stress index", horizon_days),
  single_diesel = window_prediction_bundle(raw, "us_diesel_price", "U.S. diesel retail price", horizon_days),
  mixed_brent = window_prediction_bundle_mixed(raw, "brent_close", c("wti_close", "vix_close", "dxy_close", "xle_close", "hormuz_capacity_tanker"), "Brent crude", horizon_days),
  mixed_stress = window_prediction_bundle_mixed(raw, "stress_index", c("brent_close", "brent_wti_spread", "vix_close", "dxy_close", "hormuz_capacity_tanker"), "Stress index", horizon_days),
  mixed_diesel = window_prediction_bundle_mixed(raw, "us_diesel_price", c("brent_close", "wti_close", "dxy_close", "vix_close"), "U.S. diesel retail price", horizon_days)
)

single_brent_dual_table <- bind_rows(windowed_predictions$single_brent$last_12m, windowed_predictions$single_brent$ytd_2026)
single_hormuz_dual_table <- bind_rows(windowed_predictions$single_hormuz$last_12m, windowed_predictions$single_hormuz$ytd_2026)
single_stress_dual_table <- bind_rows(windowed_predictions$single_stress$last_12m, windowed_predictions$single_stress$ytd_2026)
single_diesel_dual_table <- bind_rows(windowed_predictions$single_diesel$last_12m, windowed_predictions$single_diesel$ytd_2026)
mixed_brent_dual_table <- bind_rows(windowed_predictions$mixed_brent$last_12m, windowed_predictions$mixed_brent$ytd_2026)
mixed_stress_dual_table <- bind_rows(windowed_predictions$mixed_stress$last_12m, windowed_predictions$mixed_stress$ytd_2026)
mixed_diesel_dual_table <- bind_rows(windowed_predictions$mixed_diesel$last_12m, windowed_predictions$mixed_diesel$ytd_2026)

final_summary_table <- bind_rows(
  comparison %>% transmute(Section = "Forecast comparison", Signal, Date = as.character(latest_row$date[[1]]), Value = Latest, Note = "Latest observed value"),
  single_brent_dual_table %>% transmute(Section = "Brent single dual", Signal, Date, Value = Forecast, Note = paste(Model, Horizon)),
  mixed_brent_dual_table %>% transmute(Section = "Brent mixed dual", Signal, Date, Value = Forecast, Note = paste(Model, Horizon)),
  single_stress_dual_table %>% transmute(Section = "Stress single dual", Signal, Date, Value = Forecast, Note = paste(Model, Horizon)),
  mixed_stress_dual_table %>% transmute(Section = "Stress mixed dual", Signal, Date, Value = Forecast, Note = paste(Model, Horizon))
) %>% mutate(Value = round(Value, 2))

state <- list(
  meta = list(
    title = "arewefuckedyet_micah",
    subtitle = "Oil shock, Strait of Hormuz disruption, and systemic stress",
    author = "OpenBB + Prophet report",
    generated_at = format(Sys.time(), "%B %d, %Y %H:%M:%S %Z"),
    header_label = header_label,
    horizon_days = horizon_days,
    warnings = unname(unlist(meta$warnings)),
    latest = list(
      brent = round(latest_row$brent_close[[1]], 2),
      hormuz_tanker_capacity = round(latest_row$hormuz_capacity_tanker[[1]], 0),
      stress_index = round(latest_row$stress_index[[1]], 1)
    )
  ),
  tables = list(
    warning_text = to_rows(tibble(Note = if (length(meta$warnings) == 0) "No dataset export warnings." else unname(unlist(meta$warnings)))),
    aaa_snapshot = to_rows(aaa_table),
    indicator = to_rows(indicator_table),
    indicator_history = to_rows(indicator_history_table),
    single_brent = to_rows(single_brent_dual_table),
    single_hormuz = to_rows(single_hormuz_dual_table),
    single_stress = to_rows(single_stress_dual_table),
    single_diesel = to_rows(single_diesel_dual_table),
    mixed_brent = to_rows(mixed_brent_dual_table),
    mixed_stress = to_rows(mixed_stress_dual_table),
    mixed_diesel = to_rows(mixed_diesel_dual_table),
    truth_gap = to_rows(truth_gap_table),
    comparison = to_rows(comparison),
    final_summary = to_rows(final_summary_table)
  ),
  plots = list(
    indicator_history = make_indexed_plot_state(
      raw,
      c("brent_close", "wti_close", "vix_close", "dxy_close", "hormuz_capacity_tanker", "stress_index"),
      list(brent_close = "Brent", wti_close = "WTI", vix_close = "VIX", dxy_close = "DXY", hormuz_capacity_tanker = "Hormuz tanker capacity", stress_index = "Stress index"),
      list(brent_close = "#B64926", wti_close = "#CE7D30", vix_close = "#143A5E", dxy_close = "#527A8A", hormuz_capacity_tanker = "#6F5C3A", stress_index = "#2E8B57"),
      "Indexed signal history",
      "All series rebased to 100 at the left edge for shape comparison"
    ),
    single_brent = make_prophet_plot_state(brent_single, "Brent crude single-signal forecast", "Univariate Prophet model using Brent history only", "USD per barrel"),
    single_hormuz = make_prophet_plot_state(hormuz_single, "Hormuz tanker-capacity single-signal forecast", "Univariate Prophet model for chokepoint tanker flow", "Estimated metric tons"),
    single_stress = make_prophet_plot_state(stress_single, "Composite stress index single-signal forecast", "Univariate Prophet model for the house stress index", "Index points"),
    single_diesel = make_prophet_plot_state(diesel_single, "U.S. diesel retail price single-signal forecast", "Prophet forecast using EIA weekly U.S. diesel retail history", "USD per gallon"),
    mixed_brent = make_prophet_plot_state(brent_mixed, "Brent mixed-signal forecast", "Prophet with WTI, VIX, DXY, xle_close, and Hormuz tanker capacity as external regressors", "USD per barrel"),
    mixed_stress = make_prophet_plot_state(stress_mixed, "Composite stress index mixed-signal forecast", "Prophet with oil, spread, volatility, dollar, and shipping regressors", "Index points"),
    mixed_diesel = make_prophet_plot_state(diesel_mixed, "U.S. diesel price mixed-signal forecast", "Prophet with Brent, WTI, DXY, and VIX as external regressors", "USD per gallon"),
    truth_gap = make_indexed_plot_state(
      raw,
      c("brent_close", "us_regular_gas_price", "us_diesel_price", "consumer_truth_gap"),
      list(brent_close = "Brent crude", us_regular_gas_price = "Retail gasoline", us_diesel_price = "Retail diesel", consumer_truth_gap = "Consumer truth gap"),
      list(brent_close = "#B64926", us_regular_gas_price = "#527A8A", us_diesel_price = "#2E8B57", consumer_truth_gap = "#6F5C3A"),
      "Is the market telling the truth vs consumer prices?",
      "Indexed comparison of crude, retail gasoline, retail diesel, and the crude-to-consumer gap"
    )
  ),
  ai_requests = list(
    aaa_snapshot = list(title = "AAA Consumer Snapshot", table_key = "aaa_snapshot", context = c("This table is the live consumer-facing retail fuel snapshot scraped from AAA.", "Comment on immediate consumer pain levels and near-term retail pressure.")),
    indicator_history = list(title = "Indicator Deck", table_key = "indicator_history", context = c("This section summarizes recent observations behind the indexed history chart.", "Comment on oil, volatility, dollar, shipping flow, and the composite stress index together.")),
    single_brent = list(title = "Brent Crude Single-Signal Dual-Forecast", table_key = "single_brent", context = c("This table compares two univariate Prophet models for Brent crude: one trained on the last 12 months, and one trained only on 2026 data.", "Compare the two forecast families. Discuss whether 2026-only data implies a more aggressive or different trend than the full year.")),
    single_hormuz = list(title = "Hormuz Tanker Capacity Dual-Forecast", table_key = "single_hormuz", context = c("This table compares two models for projected tanker-capacity throughput: last-12-months vs 2026-only.", "Compare the two forecast families. Identify if the 2026-only window suggests accelerating chokepoint degradation.")),
    single_stress = list(title = "Stress Index Dual-Forecast", table_key = "single_stress", context = c("This table compares last-12-months vs 2026-only univariate stress index forecasts.", "Compare the two forecast families. Note if recent 2026 volatility is causing the short-window model to diverge from the long-window one.")),
    single_diesel = list(title = "US Diesel Prices Dual-Forecast", table_key = "single_diesel", context = c("This table compares last-12-months vs 2026-only diesel price forecasts.", "Compare the two forecast families. Discuss whether recent price action is skewing the 2026 model higher.")),
    mixed_brent = list(title = "Brent Mixed-Signal Dual-Forecast", table_key = "mixed_brent", context = c("This table compares multivariate forecasts using last-12-months vs 2026-only training windows.", "Compare the two forecast families. Discuss whether the addition of 2026-specific regressors changes the outlook.")),
    mixed_stress = list(title = "Stress Index Mixed-Signal Dual-Forecast", table_key = "mixed_stress", context = c("This table compares multivariate stress-index forecasts using last-12-months vs 2026-only training windows.", "Compare the two forecast families. Note convergence or divergence in broader risk scenarios.")),
    mixed_diesel = list(title = "US Diesel Mixed-Signal Dual-Forecast", table_key = "mixed_diesel", context = c("This table compares multivariate diesel retail price forecasts using last-12-months vs 2026-only training windows.", "Compare the two forecast families. Explain if the 2026-only view suggests a decoupling from macro inputs.")),
    truth_gap = list(title = "Market Truth Vs Consumer Prices", table_key = "truth_gap", context = c("The consumer truth gap compares retail fuel prices against crude translated into per-gallon terms.", "Discuss whether consumer prices are validating, lagging, or overstating what the market is saying.")),
    comparison = list(title = "Forecast Comparison", table_key = "comparison", context = c("This section compares latest values with end-of-horizon single-signal and mixed-signal forecasts.", "Highlight where model disagreement or convergence matters most.")),
    final_summary = list(title = "Final AI Analysis", table_key = "final_summary", context = c("This is the closing summary for the entire report.", "Synthesize oil, Hormuz flow, diesel, retail consumer pressure, and the market-truth gap into a concise conclusion. Specifically address the discrepancy between long-term and 2026-only model outlooks."))
  )
)

writeLines(toJSON(state, auto_unbox = TRUE, pretty = TRUE, null = "null", digits = 10), options$output)
