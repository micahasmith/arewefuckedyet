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

required_packages <- c("prophet", "dplyr", "tidyr", "readr", "jsonlite", "tibble", "forecast")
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
library(forecast)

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

fit_arima_windowed <- function(data, target, horizon_days) {
  windowed <- data %>% filter(format(date, "%Y") == "2026")
  train_ts <- ts(windowed[[target]], frequency = 365)
  model <- auto.arima(train_ts)
  fc <- forecast(model, h = horizon_days)
  
  # Map back to dates
  history_end <- max(windowed$date)
  future_dates <- history_end + (1:horizon_days)
  
  forecast_df <- tibble(
    ds = future_dates,
    yhat = as.numeric(fc$mean),
    yhat_lower = as.numeric(fc$lower[, 2]), # 95% interval
    yhat_upper = as.numeric(fc$upper[, 2])
  )
  list(train = windowed %>% transmute(ds = date, y = .data[[target]]), forecast = forecast_df)
}

fit_single_signal_windowed <- function(data, target, horizon_days, mode) {
  if (mode == "last_12m") {
    windowed <- data %>% filter(date >= max(data$date) - 365)
    return(fit_single_signal(windowed, target, horizon_days))
  } else if (mode == "ytd_2026") {
    return(fit_arima_windowed(data, target, horizon_days))
  }
  stop(sprintf("Unsupported mode: %s", mode), call. = FALSE)
}

forecast_snapshot_table <- function(result, signal_label, horizon_days, mode_label) {
  history_end <- max(result$train$ds)
  future <- result$forecast %>% filter(ds > history_end) %>% arrange(ds)
  target_days <- c(30, 60, 90)
  target_days <- target_days[target_days <= horizon_days]
  bind_rows(lapply(target_days, function(day_n) {
    row <- if (day_n <= nrow(future)) future %>% slice(day_n) else future %>% tail(1)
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
    last_12m = last_12m_result,
    ytd_2026 = ytd_2026_result,
    table_last_12m = forecast_snapshot_table(last_12m_result, signal_label, horizon_days, "Last-12-month model (Prophet)"),
    table_ytd_2026 = forecast_snapshot_table(ytd_2026_result, signal_label, horizon_days, "2026-only model (ARIMA)")
  )
}

# Redefine bundles using new naming
bundle_brent <- window_prediction_bundle(raw, "brent_close", "Brent crude", horizon_days)
bundle_hormuz <- window_prediction_bundle(raw, "hormuz_capacity_tanker", "Hormuz tanker capacity", horizon_days)
bundle_stress <- window_prediction_bundle(raw, "stress_index", "Stress index", horizon_days)
bundle_diesel <- window_prediction_bundle(raw, "us_diesel_price", "U.S. diesel retail price", horizon_days)

make_dual_plot_state <- function(bundle, title, subtitle, y_label) {
  # History for the last 12 months
  history <- bundle$last_12m$train %>% transmute(ds = as.character(ds), actual = y)
  
  # Forecast for the 12m Prophet model
  fc_12m <- bundle$last_12m$forecast %>% transmute(
    ds = as.character(ds), yhat, yhat_lower, yhat_upper
  )
  
  # Forecast for the 2026 ARIMA model
  fc_2026 <- bundle$ytd_2026$forecast %>% transmute(
    ds = as.character(ds), yhat, yhat_lower, yhat_upper
  )
  
  list(
    kind = "prophet_dual",
    title = title,
    subtitle = subtitle,
    y_label = y_label,
    history = history,
    fc_12m = fc_12m,
    fc_2026 = fc_2026
  )
}

history_snapshot_table <- function(data, columns) {
  data %>%
    select(all_of(columns)) %>%
    tail(10) %>%
    mutate(across(where(is.numeric), ~ round(.x, 2)))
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

# Redefine bundles using new naming
bundle_brent <- window_prediction_bundle(raw, "brent_close", "Brent crude", horizon_days)
bundle_hormuz <- window_prediction_bundle(raw, "hormuz_capacity_tanker", "Hormuz tanker capacity", horizon_days)
bundle_stress <- window_prediction_bundle(raw, "stress_index", "Stress index", horizon_days)
bundle_diesel <- window_prediction_bundle(raw, "us_diesel_price", "U.S. diesel retail price", horizon_days)

make_dual_plot_state <- function(bundle, title, subtitle, y_label) {
  # History for the last 12 months
  history <- bundle$last_12m$train %>% transmute(ds = as.character(ds), actual = y)
  
  # Forecast for the 12m Prophet model
  fc_12m <- bundle$last_12m$forecast %>% transmute(
    ds = as.character(ds), yhat, yhat_lower, yhat_upper
  )
  
  # Forecast for the 2026 ARIMA model
  fc_2026 <- bundle$ytd_2026$forecast %>% transmute(
    ds = as.character(ds), yhat, yhat_lower, yhat_upper
  )
  
  list(
    kind = "prophet_dual",
    title = title,
    subtitle = subtitle,
    y_label = y_label,
    history = history,
    fc_12m = fc_12m,
    fc_2026 = fc_2026
  )
}

single_brent_dual_table <- bind_rows(bundle_brent$table_last_12m, bundle_brent$table_ytd_2026)
single_hormuz_dual_table <- bind_rows(bundle_hormuz$table_last_12m, bundle_hormuz$table_ytd_2026)
single_stress_dual_table <- bind_rows(bundle_stress$table_last_12m, bundle_stress$table_ytd_2026)
single_diesel_dual_table <- bind_rows(bundle_diesel$table_last_12m, bundle_diesel$table_ytd_2026)

final_summary_table <- bind_rows(
  comparison %>% transmute(Section = "Forecast comparison", Signal, Date = as.character(latest_row$date[[1]]), Value = Latest, Note = "Latest observed value"),
  single_brent_dual_table %>% transmute(Section = "Brent single dual", Signal, Date, Value = Forecast, Note = paste(Model, Horizon)),
  single_stress_dual_table %>% transmute(Section = "Stress single dual", Signal, Date, Value = Forecast, Note = paste(Model, Horizon))
) %>% mutate(Value = round(Value, 2))

macro_path <- "reports/data/us_oil_macro_20y.csv"
macro_summary_table <- tibble(Metric = "No macro data found", Value = 0, Note = "")
if (file.exists(macro_path)) {
  macro_raw <- read_csv(macro_path, show_col_types = FALSE)
  latest_macro <- tail(macro_raw, 1)
  avg_12m_macro <- tail(macro_raw, 52) %>% summarize(across(where(is.numeric), mean))
  
  macro_summary_table <- tribble(
    ~Metric, ~Value, ~Note,
    "Latest Crude Imports", latest_macro$imports, "k bbl/day",
    "Latest Crude Exports", latest_macro$exports, "k bbl/day",
    "Latest Net Exports", latest_macro$net_exports, "k bbl/day (Negative = Net Importer)",
    "Latest SPR Stocks", latest_macro$spr, "k bbl",
    "Latest Import Burden", latest_macro$import_burden, "Index (DXY * Imports)",
    "12m Avg Net Exports", avg_12m_macro$net_exports, "k bbl/day",
    "12m Avg Import Burden", avg_12m_macro$import_burden, "Index"
  ) %>% mutate(Value = round(Value, 2))
}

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
    truth_gap = to_rows(truth_gap_table),
    comparison = to_rows(comparison),
    macro_summary = to_rows(macro_summary_table),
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
    single_brent = make_dual_plot_state(bundle_brent, "Brent crude dual-forecast", "Blue: 12-month Prophet | Purple: 2026-only ARIMA", "USD per barrel"),
    single_hormuz = make_dual_plot_state(bundle_hormuz, "Hormuz tanker-capacity dual-forecast", "Blue: 12-month Prophet | Purple: 2026-only ARIMA", "Estimated metric tons"),
    single_stress = make_dual_plot_state(bundle_stress, "Composite stress index dual-forecast", "Blue: 12-month Prophet | Purple: 2026-only ARIMA", "Index points"),
    single_diesel = make_dual_plot_state(bundle_diesel, "U.S. diesel retail price dual-forecast", "Blue: 12-month Prophet | Purple: 2026-only ARIMA", "USD per gallon"),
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
    aaa_snapshot = list(title = "AAA Consumer Snapshot", table_key = "aaa_snapshot", context = c("Evaluate the immediate trajectory of consumer pain.", "Is the retail consumer approaching a breaking point? Pick an opinionated stance on whether these specific gas and diesel prices signal imminent demand destruction.")),
    indicator_history = list(title = "Indicator Deck", table_key = "indicator_history", context = c("Analyze the convergence of oil, volatility (VIX), dollar strength (DXY), and shipping flow (Hormuz).", "Make a definitive call: Are these indicators signaling a coordinated systemic stress event, or is this isolated market noise? State your position clearly based on the data.")),
    single_brent = list(title = "Brent Crude Dual-Forecast (Prophet vs ARIMA)", table_key = "single_brent", context = c("Contrast the 12-month Prophet baseline against the 2026-only ARIMA momentum model.", "ARIMA is heavily weighted toward recent 2026 action. You must decide: Is the 2026 momentum a temporary deviation, or is it structurally breaking the 12-month baseline? State your opinion explicitly.")),
    single_hormuz = list(title = "Hormuz Tanker Capacity Dual-Forecast (Prophet vs ARIMA)", table_key = "single_hormuz", context = c("Evaluate the dual-forecast for Hormuz tanker capacity.", "Take a firm position: Does the ARIMA short-term model suggest an accelerating geopolitical blockade, or does the long-term Prophet model indicate resilience? Pick a side and defend it.")),
    single_stress = list(title = "Stress Index Dual-Forecast (Prophet vs ARIMA)", table_key = "single_stress", context = c("Analyze the composite stress index trajectory.", "Make an opinionated decision: Is the risk regime worsening irreversibly according to the ARIMA momentum, or will it revert to the Prophet mean? State what the future holds.")),
    single_diesel = list(title = "US Diesel Prices Dual-Forecast (Prophet vs ARIMA)", table_key = "single_diesel", context = c("Examine the dual-forecast for U.S. retail diesel.", "Take a definitive stance on freight and logistics costs: Will the short-term momentum (ARIMA) trigger a supply-chain inflation shock, or is the 12-month baseline accurate?")),
    truth_gap = list(title = "Market Truth Vs Consumer Prices", table_key = "truth_gap", context = c("The 'Truth Gap' compares retail prices against wholesale crude.", "Are retail fuel providers artificially inflating prices beyond what crude justifies? Make an opinionated call on whether the market is lying to the consumer.")),
    macro_analysis = list(title = "US Oil Macro: The Import Burden Hypothesis", table_key = "macro_summary", context = c("Analyze the 'Import Burden' index (DXY * Imports) alongside Net Exports.", "You must take a controversial and opinionated stance: Is the U.S. narrative of 'Energy Independence' mathematically false based on this data? Are consumer prices actually tethered to the cost of importing foreign oil using strong dollars? Pick a side.")),
    comparison = list(title = "Forecast Comparison", table_key = "comparison", context = c("Review the divergence between the baseline and momentum forecasts across all signals.", "Identify the single greatest risk vector. Make a bold prediction about which signal will break first.")),
    final_summary = list(title = "Final AI Analysis", table_key = "final_summary", context = c("Synthesize all data: Oil, Hormuz flow, Diesel, Retail Truth Gap, and Import Dependency.", "Do not write a generic summary. Deliver an aggressive, opinionated conclusion about the macroeconomic future over the next 90 days. What is the inevitable outcome?"))
  )
)

writeLines(toJSON(state, auto_unbox = TRUE, pretty = TRUE, null = "null", digits = 10), options$output)
