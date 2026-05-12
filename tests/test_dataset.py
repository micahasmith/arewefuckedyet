from __future__ import annotations

import pandas as pd

from collapse_watch import dataset as dataset_module
from collapse_watch.dataset import build_modeling_dataset
from collapse_watch.openbb_client import OpenBBFetchResult


class FakeClient:
    def market_history(self, *, symbol: str, provider: str = "yfinance", lookback_days: int = 365) -> OpenBBFetchResult:
        dates = pd.date_range("2026-01-01", periods=20, freq="D")
        base = {
            "BZ=F": 80.0,
            "CL=F": 78.0,
            "^VIX": 18.0,
            "DX-Y.NYB": 102.0,
            "XLE": 90.0,
            "SPY": 550.0,
        }[symbol]
        frame = pd.DataFrame(
            {
                "date": dates,
                "open": [base] * len(dates),
                "high": [base + 1] * len(dates),
                "low": [base - 1] * len(dates),
                "close": [base + idx for idx in range(len(dates))],
                "volume": [1000 + idx for idx in range(len(dates))],
            }
        )
        return OpenBBFetchResult(frame=frame)

    def hormuz_volume(self, *, provider: str = "imf", lookback_days: int = 365) -> OpenBBFetchResult:
        dates = pd.date_range("2026-01-01", periods=20, freq="D")
        frame = pd.DataFrame(
            {
                "date": dates,
                "vessels_total": [10] * len(dates),
                "vessels_tanker": [4] * len(dates),
                "capacity_total": [200000 - (idx * 1000) for idx in range(len(dates))],
                "capacity_tanker": [100000 - (idx * 500) for idx in range(len(dates))],
                "capacity_cargo": [100000 - (idx * 500) for idx in range(len(dates))],
            }
        )
        return OpenBBFetchResult(frame=frame)


def test_build_modeling_dataset_includes_forecast_columns(monkeypatch) -> None:
    def fake_consumer_history() -> pd.DataFrame:
        dates = pd.date_range("2026-01-01", periods=20, freq="D")
        return pd.DataFrame(
            {
                "date": dates,
                "us_regular_gas_price": [3.0 + (idx * 0.01) for idx in range(len(dates))],
                "us_diesel_price": [3.5 + (idx * 0.02) for idx in range(len(dates))],
            }
        )

    def fake_aaa_snapshot() -> dict[str, float | str]:
        return {"source": "AAA", "diesel_current": 5.64, "regular_current": 4.50}

    monkeypatch.setattr(dataset_module, "fetch_eia_consumer_fuel_history", fake_consumer_history)
    monkeypatch.setattr(dataset_module, "fetch_aaa_snapshot", fake_aaa_snapshot)

    bundle = build_modeling_dataset(FakeClient(), lookback_days=120)
    frame = bundle.frame
    assert "brent_close" in frame.columns
    assert "hormuz_capacity_tanker" in frame.columns
    assert "stress_index" in frame.columns
    assert "brent_wti_spread" in frame.columns
    assert "us_diesel_price" in frame.columns
    assert "consumer_truth_gap" in frame.columns
    assert frame["stress_index"].between(0, 100).all()
    assert bundle.metadata["aaa_snapshot"]["diesel_current"] == 5.64
    assert len(frame) == 20
