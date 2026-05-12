from __future__ import annotations

from datetime import date, timedelta

import numpy as np
import pandas as pd

from collapse_watch.models import ComponentScore, RiskReport
from collapse_watch.openbb_client import OpenBBClient


def _clip_score(value: float) -> float:
    return float(max(0.0, min(100.0, value)))


def _series_column(frame: pd.DataFrame, *candidates: str) -> str:
    lowered = {column.lower(): column for column in frame.columns}
    for candidate in candidates:
        if candidate.lower() in lowered:
            return lowered[candidate.lower()]
    raise KeyError(f"None of the candidate columns were found: {candidates}")


def score_oil_stress(frame: pd.DataFrame) -> ComponentScore:
    if frame.empty:
        return ComponentScore("oil_stress", 0.0, "No oil data available.")

    date_col = _series_column(frame, "date")
    close_col = _series_column(frame, "close")
    oil = frame.copy()
    oil[date_col] = pd.to_datetime(oil[date_col], errors="coerce")
    oil = oil.dropna(subset=[date_col, close_col]).sort_values(date_col)

    closes = oil[close_col].astype(float)
    latest = float(closes.iloc[-1])
    trailing = closes.tail(min(90, len(closes)))
    baseline = float(trailing.mean())
    pct_above_baseline = ((latest / baseline) - 1.0) * 100 if baseline else 0.0
    return_5d = (
        ((latest / float(closes.iloc[-6])) - 1.0) * 100 if len(closes) >= 6 else 0.0
    )
    daily_returns = closes.pct_change().dropna()
    annualized_vol = (
        float(daily_returns.tail(min(30, len(daily_returns))).std() * np.sqrt(252) * 100)
        if not daily_returns.empty
        else 0.0
    )

    score = _clip_score(
        pct_above_baseline * 2.4
        + max(return_5d, 0.0) * 2.2
        + max(annualized_vol - 20.0, 0.0) * 1.3
    )
    summary = (
        f"Brent is {pct_above_baseline:.1f}% above its trailing mean with a "
        f"{return_5d:.1f}% 5-day move."
    )
    metrics = {
        "latest_brent": round(latest, 2),
        "trailing_mean_90d": round(baseline, 2),
        "pct_above_mean": round(pct_above_baseline, 2),
        "return_5d_pct": round(return_5d, 2),
        "annualized_vol_pct": round(annualized_vol, 2),
    }
    return ComponentScore("oil_stress", score, summary, metrics)


def score_flow_stress(frame: pd.DataFrame) -> ComponentScore:
    if frame.empty:
        return ComponentScore("flow_stress", 0.0, "No Strait of Hormuz volume data available.")

    vol = frame.copy()
    date_col = _series_column(vol, "date")
    total_col = _series_column(vol, "capacity_total")
    tanker_col = _series_column(vol, "capacity_tanker")
    vol[date_col] = pd.to_datetime(vol[date_col], errors="coerce")
    vol = vol.dropna(subset=[date_col, total_col, tanker_col]).sort_values(date_col)

    total = vol[total_col].astype(float)
    tanker = vol[tanker_col].astype(float)

    latest_total = float(total.iloc[-1])
    latest_tanker = float(tanker.iloc[-1])
    baseline_total = float(total.tail(min(60, len(total))).mean())
    baseline_tanker = float(tanker.tail(min(60, len(tanker))).mean())

    total_drop = max(0.0, (1.0 - (latest_total / baseline_total)) * 100) if baseline_total else 0.0
    tanker_drop = max(0.0, (1.0 - (latest_tanker / baseline_tanker)) * 100) if baseline_tanker else 0.0

    score = _clip_score(total_drop * 1.7 + tanker_drop * 2.3)
    summary = (
        f"Hormuz throughput is down {total_drop:.1f}% overall and "
        f"{tanker_drop:.1f}% for tanker capacity versus its recent baseline."
    )
    metrics = {
        "latest_capacity_total": round(latest_total, 2),
        "latest_capacity_tanker": round(latest_tanker, 2),
        "baseline_capacity_total": round(baseline_total, 2),
        "baseline_capacity_tanker": round(baseline_tanker, 2),
        "total_drop_pct": round(total_drop, 2),
        "tanker_drop_pct": round(tanker_drop, 2),
    }
    return ComponentScore("flow_stress", score, summary, metrics)


def score_conflict_news(frame: pd.DataFrame, *, news_days: int) -> ComponentScore:
    if frame.empty:
        return ComponentScore("conflict_stress", 0.0, "No conflict-news data available.")

    news = frame.copy()
    date_col = _series_column(news, "date", "published", "published_at", "updated")
    text_columns = [
        column
        for column in news.columns
        if column.lower() in {"title", "headline", "text", "summary", "description"}
    ]

    news[date_col] = pd.to_datetime(news[date_col], errors="coerce")
    news = news.dropna(subset=[date_col]).sort_values(date_col)
    if not text_columns:
        text_columns = [date_col]

    text_blob = (
        news[text_columns]
        .fillna("")
        .astype(str)
        .agg(" ".join, axis=1)
        .str.lower()
    )

    negative_terms = [
        "attack",
        "missile",
        "strike",
        "closure",
        "blockade",
        "seizure",
        "drone",
        "sanction",
        "escalation",
        "retaliation",
    ]
    negative_hits = int(text_blob.apply(lambda value: any(term in value for term in negative_terms)).sum())

    end_day = news[date_col].max().normalize()
    recent_start = end_day - timedelta(days=max(1, news_days // 2) - 1)
    prior_start = recent_start - timedelta(days=max(1, news_days // 2))

    recent_count = int(news[news[date_col] >= recent_start].shape[0])
    prior_count = int(
        news[(news[date_col] >= prior_start) & (news[date_col] < recent_start)].shape[0]
    )
    acceleration = ((recent_count / prior_count) - 1.0) * 100 if prior_count else (100.0 if recent_count else 0.0)
    negativity_ratio = (negative_hits / len(news)) * 100 if len(news) else 0.0

    score = _clip_score(recent_count * 1.4 + max(acceleration, 0.0) * 0.35 + negativity_ratio * 0.35)
    summary = (
        f"Recent conflict coverage produced {recent_count} articles, "
        f"with {acceleration:.1f}% acceleration versus the prior window."
    )
    metrics = {
        "article_count": int(len(news)),
        "recent_count": recent_count,
        "prior_count": prior_count,
        "acceleration_pct": round(acceleration, 2),
        "negative_hit_ratio_pct": round(negativity_ratio, 2),
    }
    return ComponentScore("conflict_stress", score, summary, metrics)


def combine_scores(*components: ComponentScore) -> tuple[float, str, str]:
    weights = {
        "oil_stress": 0.45,
        "flow_stress": 0.35,
        "conflict_stress": 0.20,
    }
    total = sum(component.score * weights.get(component.name, 0.0) for component in components)
    total = round(total, 1)

    if total >= 75:
        level = "critical"
        headline = "Conditions point to severe oil-shock risk and broad systemic stress."
    elif total >= 55:
        level = "elevated"
        headline = "Signals show meaningful oil-shock and transit disruption pressure."
    elif total >= 30:
        level = "guarded"
        headline = "Stress indicators are active, but not yet in full shock territory."
    else:
        level = "stable"
        headline = "No major cross-signal shock is currently visible in the monitored data."

    return total, level, headline


def build_report(
    client: OpenBBClient,
    *,
    lookback_days: int = 180,
    news_days: int = 14,
) -> RiskReport:
    warnings: list[str] = []

    oil_result = client.oil_history(lookback_days=lookback_days)
    flow_result = client.hormuz_volume(lookback_days=lookback_days)
    news_result = client.conflict_news(news_days=news_days)

    warnings.extend(oil_result.warnings)
    warnings.extend(flow_result.warnings)
    warnings.extend(news_result.warnings)

    oil_component = score_oil_stress(oil_result.frame)
    flow_component = score_flow_stress(flow_result.frame)
    news_component = score_conflict_news(news_result.frame, news_days=news_days)
    total_score, level, headline = combine_scores(
        oil_component, flow_component, news_component
    )

    return RiskReport(
        generated_on=date.today(),
        total_score=total_score,
        level=level,
        headline=headline,
        components=[oil_component, flow_component, news_component],
        warnings=warnings,
    )
