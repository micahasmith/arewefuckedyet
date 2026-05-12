from __future__ import annotations

from dataclasses import dataclass
from io import BytesIO, StringIO
import json
from pathlib import Path
import subprocess

import numpy as np
import pandas as pd

from collapse_watch.openbb_client import OpenBBClient
from collapse_watch.signals import _clip_score


@dataclass
class DatasetBundle:
    frame: pd.DataFrame
    warnings: list[str]
    metadata: dict


def _normalize_market_frame(frame: pd.DataFrame, prefix: str) -> pd.DataFrame:
    normalized = frame.copy()
    normalized["date"] = pd.to_datetime(normalized["date"], errors="coerce")
    normalized = normalized.dropna(subset=["date"]).sort_values("date")
    columns = {}
    for column in ("open", "high", "low", "close", "volume"):
        if column in normalized.columns:
            columns[column] = f"{prefix}_{column}"
    normalized = normalized.rename(columns=columns)
    keep = ["date", *columns.values()]
    return normalized[keep]


def _normalize_hormuz_frame(frame: pd.DataFrame) -> pd.DataFrame:
    normalized = frame.copy()
    normalized["date"] = pd.to_datetime(normalized["date"], errors="coerce")
    normalized = normalized.dropna(subset=["date"]).sort_values("date")
    keep = [
        "date",
        "vessels_total",
        "vessels_tanker",
        "capacity_total",
        "capacity_tanker",
        "capacity_cargo",
    ]
    return normalized[keep].rename(
        columns={
            "vessels_total": "hormuz_vessels_total",
            "vessels_tanker": "hormuz_vessels_tanker",
            "capacity_total": "hormuz_capacity_total",
            "capacity_tanker": "hormuz_capacity_tanker",
            "capacity_cargo": "hormuz_capacity_cargo",
        }
    )


def _zscore(series: pd.Series) -> pd.Series:
    valid = series.dropna()
    if valid.empty:
        return pd.Series(np.nan, index=series.index)
    std = valid.std()
    if std == 0 or pd.isna(std):
        return pd.Series(0.0, index=series.index)
    return (series - valid.mean()) / std


def _safe_pct_change(series: pd.Series, periods: int = 1) -> pd.Series:
    result = series.astype(float).pct_change(periods=periods)
    return result.replace([np.inf, -np.inf], np.nan)


def _curl_text(url: str) -> str:
    result = subprocess.run(
        ["curl", "-L", "-s", url],
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout


def _curl_bytes(url: str) -> bytes:
    result = subprocess.run(
        ["curl", "-L", "-s", url],
        check=True,
        capture_output=True,
    )
    return result.stdout


def fetch_aaa_snapshot() -> dict[str, float | str]:
    html = _curl_text("https://gasprices.aaa.com/")
    tables = pd.read_html(StringIO(html))
    fuel_table = next(
        table for table in tables if "Diesel" in table.columns and "Regular" in table.columns
    )
    fuel_table = fuel_table.rename(columns={fuel_table.columns[0]: "label"})
    fuel_table["label"] = fuel_table["label"].astype(str).str.strip()

    def _lookup(row_label: str, column: str) -> float | None:
        row = fuel_table[fuel_table["label"] == row_label]
        if row.empty:
            return None
        value = str(row.iloc[0][column]).replace("$", "").replace(",", "").strip()
        return float(value) if value not in {"", "nan", "None"} else None

    return {
        "source": "AAA",
        "regular_current": _lookup("Current Avg.", "Regular"),
        "regular_yesterday": _lookup("Yesterday Avg.", "Regular"),
        "diesel_current": _lookup("Current Avg.", "Diesel"),
        "diesel_yesterday": _lookup("Yesterday Avg.", "Diesel"),
        "diesel_week_ago": _lookup("Week Ago Avg.", "Diesel"),
        "diesel_month_ago": _lookup("Month Ago Avg.", "Diesel"),
        "diesel_year_ago": _lookup("Year Ago Avg.", "Diesel"),
    }


def fetch_eia_consumer_fuel_history() -> pd.DataFrame:
    raw_bytes = _curl_bytes("https://www.eia.gov/dnav/pet/xls/PET_PRI_GND_DCUS_NUS_W.xls")
    workbook = pd.ExcelFile(BytesIO(raw_bytes))
    sheet = workbook.parse("Data 1")

    renamed = sheet.rename(
        columns={
            sheet.columns[0]: "date",
            sheet.columns[3]: "us_regular_gas_price",
            sheet.columns[12]: "us_diesel_price",
        }
    )
    keep = renamed[["date", "us_regular_gas_price", "us_diesel_price"]].copy()
    keep["date"] = pd.to_datetime(keep["date"], errors="coerce", format="mixed")
    keep = keep.dropna(subset=["date"]).sort_values("date")
    keep["us_regular_gas_price"] = pd.to_numeric(keep["us_regular_gas_price"], errors="coerce")
    keep["us_diesel_price"] = pd.to_numeric(keep["us_diesel_price"], errors="coerce")
    return keep


def build_modeling_dataset(
    client: OpenBBClient,
    *,
    lookback_days: int = 365,
) -> DatasetBundle:
    warnings: list[str] = []
    metadata: dict[str, object] = {}

    market_symbols = {
        "brent": "BZ=F",
        "wti": "CL=F",
        "vix": "^VIX",
        "dxy": "DX-Y.NYB",
        "xle": "XLE",
        "spy": "SPY",
    }

    frames: list[pd.DataFrame] = []
    for prefix, symbol in market_symbols.items():
        result = client.market_history(symbol=symbol, lookback_days=lookback_days)
        warnings.extend(result.warnings)
        frames.append(_normalize_market_frame(result.frame, prefix))

    hormuz_result = client.hormuz_volume(lookback_days=lookback_days)
    warnings.extend(hormuz_result.warnings)
    frames.append(_normalize_hormuz_frame(hormuz_result.frame))

    try:
        consumer_prices = fetch_eia_consumer_fuel_history()
        frames.append(consumer_prices)
    except Exception as exc:
        warnings.append(f"EIA diesel/gasoline history fetch failed: {exc}")

    try:
        metadata["aaa_snapshot"] = fetch_aaa_snapshot()
    except Exception as exc:
        warnings.append(f"AAA current fuel snapshot fetch failed: {exc}")
        metadata["aaa_snapshot"] = {}

    merged = frames[0]
    for frame in frames[1:]:
        merged = merged.merge(frame, on="date", how="outer")

    merged = merged.sort_values("date").reset_index(drop=True)
    numeric_columns = [column for column in merged.columns if column != "date"]
    merged[numeric_columns] = merged[numeric_columns].apply(pd.to_numeric, errors="coerce")
    merged[numeric_columns] = merged[numeric_columns].interpolate(limit_direction="both")

    merged["brent_wti_spread"] = merged["brent_close"] - merged["wti_close"]
    merged["hormuz_tanker_share"] = (
        merged["hormuz_capacity_tanker"] / merged["hormuz_capacity_total"]
    ).replace([np.inf, -np.inf], np.nan)
    merged["oil_equity_ratio"] = (
        merged["brent_close"] / merged["xle_close"]
    ).replace([np.inf, -np.inf], np.nan)

    merged["brent_return_7d"] = _safe_pct_change(merged["brent_close"], periods=7)
    merged["vix_return_7d"] = _safe_pct_change(merged["vix_close"], periods=7)
    merged["dxy_return_7d"] = _safe_pct_change(merged["dxy_close"], periods=7)
    merged["hormuz_tanker_change_7d"] = _safe_pct_change(
        merged["hormuz_capacity_tanker"], periods=7
    )
    merged["diesel_return_7d"] = _safe_pct_change(merged["us_diesel_price"], periods=7)
    merged["gasoline_return_7d"] = _safe_pct_change(merged["us_regular_gas_price"], periods=7)
    merged["brent_per_gallon"] = merged["brent_close"] / 42.0
    merged["wti_per_gallon"] = merged["wti_close"] / 42.0
    merged["diesel_crude_gap"] = merged["us_diesel_price"] - merged["brent_per_gallon"]
    merged["gasoline_crude_gap"] = merged["us_regular_gas_price"] - merged["wti_per_gallon"]
    merged["consumer_truth_gap"] = (
        0.6 * merged["diesel_crude_gap"] + 0.4 * merged["gasoline_crude_gap"]
    )

    stress_raw = (
        0.35 * _zscore(merged["brent_close"])
        + 0.15 * _zscore(merged["brent_wti_spread"])
        + 0.20 * _zscore(merged["vix_close"])
        + 0.10 * _zscore(merged["dxy_close"])
        - 0.20 * _zscore(merged["hormuz_capacity_tanker"])
    )
    merged["stress_index_raw"] = stress_raw
    min_raw = stress_raw.min(skipna=True)
    max_raw = stress_raw.max(skipna=True)
    if pd.notna(min_raw) and pd.notna(max_raw) and max_raw > min_raw:
        merged["stress_index"] = ((stress_raw - min_raw) / (max_raw - min_raw)) * 100
    else:
        merged["stress_index"] = 50.0
    merged["stress_index"] = merged["stress_index"].apply(_clip_score)

    merged["date"] = merged["date"].dt.date
    return DatasetBundle(frame=merged, warnings=warnings, metadata=metadata)


def write_dataset_bundle(
    bundle: DatasetBundle,
    *,
    data_path: Path,
    metadata_path: Path,
) -> None:
    data_path.parent.mkdir(parents=True, exist_ok=True)
    metadata_path.parent.mkdir(parents=True, exist_ok=True)
    bundle.frame.to_csv(data_path, index=False)
    metadata_path.write_text(
        json.dumps(
            {
                "rows": len(bundle.frame),
                "columns": len(bundle.frame.columns),
                "warnings": bundle.warnings,
                "aaa_snapshot": bundle.metadata.get("aaa_snapshot", {}),
            },
            indent=2,
        )
    )
