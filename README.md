# Collapse Watch

`collapse-watch` is a small Python project that uses [OpenBB](https://github.com/OpenBB-finance/OpenBB) to monitor oil-shock risk linked to the Strait of Hormuz and broader international conflict.

It combines three signal families:

- Brent crude price stress from OpenBB market data
- Strait of Hormuz shipping throughput stress from OpenBB's maritime chokepoint data
- Conflict-news intensity from OpenBB world news feeds

The output is a weighted risk score with a plain-English assessment and a JSON snapshot you can plug into other tooling.

## Why this exists

This is not a literal predictor of "societal collapse". It is a monitoring tool for stress conditions that often precede broader economic strain:

- rapid oil price spikes
- tanker or cargo disruption through the Strait of Hormuz
- rising conflict-related news volume around Gulf shipping, Iran, and oil transit

## Quick start

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install --upgrade pip
python -m pip install -e .[dev]
```

Run the report:

```bash
collapse-watch run
```

Write a JSON snapshot:

```bash
collapse-watch run --json-out snapshot.json
```

Tune the lookback window:

```bash
collapse-watch run --lookback-days 180 --news-days 14
```

Export the modeling dataset used by the forecasting report:

```bash
collapse-watch export-data --lookback-days 365
```

Build the Prophet-based PDF dossier:

```bash
collapse-watch build-report --lookback-days 365 --horizon-days 90
```

## PDF forecasting dossier

The repository includes an R Markdown report at `reports/collapse_watch_report.Rmd` that renders to PDF and uses the R implementation of Prophet for:

- single-signal forecasts for Brent, Hormuz tanker capacity, and the internal stress index
- mixed-signal forecasts that combine oil, volatility, dollar, energy-equity, and shipping indicators
- companion tables plus local-LLM "AI analysis" blocks for every chart section

The data for that report is exported from Python first, so OpenBB collection stays on the Python side and Prophet modeling stays on the R side.

## OpenBB data sources

The project is built around the current OpenBB Python package and leans on providers that are commonly available without paid credentials:

- `obb.equity.price.historical(symbol="BZ=F", provider="yfinance")`
- `obb.economy.shipping.chokepoint_volume(chokepoint="strait_of_hormuz", provider="imf")`
- `obb.news.world(..., provider="fmp" | "tiingo" | "benzinga" | "intrinio")`

The first two work without extra setup in a typical install. News providers in the current OpenBB release generally require API credentials, so the CLI treats conflict-news as an optional signal and surfaces warnings when those keys are missing.

Some providers can change behavior or rate-limit. The CLI surfaces warnings and still produces a partial score when possible.

## Optional API keys for news

If you want the conflict-news signal to participate in scoring, configure at least one supported OpenBB news provider:

- FMP
- Tiingo
- Benzinga
- Intrinio

OpenBB will tell you which credential name is missing at runtime, and its settings docs explain where to place those keys.

## Report toolchain

The PDF report expects:

- `pandoc`
- a LaTeX engine such as `xelatex`
- R packages including `prophet`, `rmarkdown`, `ggplot2`, `dplyr`, `tidyr`, and `readr`

The render script will try to install missing R packages automatically. If TinyTeX is installed under `~/Library/TinyTeX`, the render script adds it to `PATH` for the report build.

## Makefile workflow

Useful targets:

- `make install`
- `make test`
- `make export-data`
- `make llm`
- `make report`

The `make llm` target starts a local `llama-server` on port `8081`, and `make report` passes the tabular forecast data to that local endpoint so each chart/table section gets an `AI analysis` write-up in the PDF.

## Risk model

The score is intentionally simple and explainable:

- Oil stress: current Brent level, recent momentum, and volatility
- Flow stress: tanker capacity and total vessel throughput versus recent baseline
- Conflict stress: recent article count and acceleration relative to the prior window

Final weights:

- Oil stress: 45%
- Flow stress: 35%
- Conflict stress: 20%

## Caveats

- OpenBB provider availability can change over time.
- News volume is a weak proxy for geopolitical escalation.
- A high score means "pay attention now", not "collapse is inevitable".

## Development

Run tests:

```bash
pytest
```
