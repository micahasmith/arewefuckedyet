from __future__ import annotations

import pandas as pd

from collapse_watch.signals import (
    combine_scores,
    score_conflict_news,
    score_flow_stress,
    score_oil_stress,
)


def test_oil_stress_scores_hot_market_higher() -> None:
    frame = pd.DataFrame(
        {
            "date": pd.date_range("2026-01-01", periods=100, freq="D"),
            "close": [70.0] * 94 + [80.0, 83.0, 86.0, 90.0, 95.0, 102.0],
        }
    )
    component = score_oil_stress(frame)
    assert component.score > 50
    assert component.metrics["latest_brent"] == 102.0


def test_flow_stress_detects_tanker_drop() -> None:
    frame = pd.DataFrame(
        {
            "date": pd.date_range("2026-01-01", periods=70, freq="D"),
            "capacity_total": [100.0] * 69 + [70.0],
            "capacity_tanker": [50.0] * 69 + [20.0],
        }
    )
    component = score_flow_stress(frame)
    assert component.score > 60
    assert component.metrics["tanker_drop_pct"] > 50


def test_conflict_news_detects_acceleration() -> None:
    frame = pd.DataFrame(
        {
            "date": pd.to_datetime(
                [
                    "2026-05-01",
                    "2026-05-02",
                    "2026-05-08",
                    "2026-05-09",
                    "2026-05-10",
                    "2026-05-11",
                    "2026-05-12",
                ]
            ),
            "headline": [
                "Shipping update",
                "Oil market calm",
                "Missile attack raises Hormuz fears",
                "Tanker seizure reported near Gulf route",
                "Retaliation risk grows",
                "Oil shipping disruption widens",
                "Strait closure fears intensify",
            ],
        }
    )
    component = score_conflict_news(frame, news_days=14)
    assert component.score > 20
    assert component.metrics["recent_count"] > component.metrics["prior_count"]


def test_combine_scores_critical_threshold() -> None:
    total, level, _ = combine_scores(
        score_oil_stress(
            pd.DataFrame(
                {
                    "date": pd.date_range("2026-01-01", periods=100, freq="D"),
                    "close": [70.0] * 99 + [120.0],
                }
            )
        ),
        score_flow_stress(
            pd.DataFrame(
                {
                    "date": pd.date_range("2026-01-01", periods=70, freq="D"),
                    "capacity_total": [100.0] * 69 + [50.0],
                    "capacity_tanker": [50.0] * 69 + [10.0],
                }
            )
        ),
        score_conflict_news(
            pd.DataFrame(
                {
                    "date": pd.to_datetime(["2026-05-10", "2026-05-11", "2026-05-12"]),
                    "headline": [
                        "Attack near Hormuz",
                        "Missile strike hits tanker route",
                        "Closure fears escalate",
                    ],
                }
            ),
            news_days=14,
        ),
    )
    assert total > 55
    assert level in {"elevated", "critical"}
