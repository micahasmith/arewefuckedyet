from __future__ import annotations

from dataclasses import dataclass, field
from datetime import date, timedelta

import pandas as pd


@dataclass
class OpenBBFetchResult:
    frame: pd.DataFrame
    warnings: list[str] = field(default_factory=list)


class OpenBBClient:
    """Tiny compatibility layer around OpenBB result objects."""

    def __init__(self) -> None:
        from openbb import obb

        self.obb = obb

    @staticmethod
    def _coerce_frame(result: object) -> pd.DataFrame:
        if hasattr(result, "to_df"):
            frame = result.to_df()
            if isinstance(frame, pd.DataFrame):
                return frame.copy()

        if hasattr(result, "model_dump"):
            dumped = result.model_dump()
            if isinstance(dumped, dict) and "results" in dumped:
                return pd.DataFrame(dumped["results"])

        if isinstance(result, list):
            return pd.DataFrame(result)

        if isinstance(result, pd.DataFrame):
            return result.copy()

        raise TypeError(f"Unsupported OpenBB result type: {type(result)!r}")

    def oil_history(
        self,
        *,
        symbol: str = "BZ=F",
        provider: str = "yfinance",
        lookback_days: int = 180,
    ) -> OpenBBFetchResult:
        end_date = date.today()
        start_date = end_date - timedelta(days=lookback_days)
        result = self.obb.equity.price.historical(
            symbol=symbol,
            provider=provider,
            start_date=start_date.isoformat(),
            end_date=end_date.isoformat(),
        )
        frame = self._coerce_frame(result).reset_index()
        return OpenBBFetchResult(frame=frame)

    def market_history(
        self,
        *,
        symbol: str,
        provider: str = "yfinance",
        lookback_days: int = 365,
    ) -> OpenBBFetchResult:
        """Fetch historical market data for a ticker-like symbol."""

        end_date = date.today()
        start_date = end_date - timedelta(days=lookback_days)
        result = self.obb.equity.price.historical(
            symbol=symbol,
            provider=provider,
            start_date=start_date.isoformat(),
            end_date=end_date.isoformat(),
        )
        frame = self._coerce_frame(result).reset_index()
        return OpenBBFetchResult(frame=frame)

    def hormuz_volume(
        self,
        *,
        provider: str = "imf",
        lookback_days: int = 180,
    ) -> OpenBBFetchResult:
        end_date = date.today()
        start_date = end_date - timedelta(days=lookback_days)
        result = self.obb.economy.shipping.chokepoint_volume(
            provider=provider,
            chokepoint="strait_of_hormuz",
            start_date=start_date.isoformat(),
            end_date=end_date.isoformat(),
        )
        frame = self._coerce_frame(result).reset_index()
        return OpenBBFetchResult(frame=frame)

    def conflict_news(
        self,
        *,
        provider: str = "fmp",
        news_days: int = 14,
        limit: int = 200,
        term: str = "hormuz",
    ) -> OpenBBFetchResult:
        end_date = date.today()
        start_date = end_date - timedelta(days=news_days)
        warnings: list[str] = []
        providers = [provider, "tiingo", "benzinga", "intrinio"]
        keywords = ["hormuz", "strait of hormuz", "iran", "tanker", "oil", "shipping"]

        for candidate in dict.fromkeys(providers):
            try:
                kwargs = {
                    "provider": candidate,
                    "start_date": start_date.isoformat(),
                    "end_date": end_date.isoformat(),
                    "limit": limit,
                }
                if candidate == "fmp":
                    kwargs["topic"] = "general"
                else:
                    kwargs["term"] = term

                result = self.obb.news.world(**kwargs)
                frame = self._coerce_frame(result).reset_index(drop=True)
                if frame.empty:
                    warnings.append(f"News provider '{candidate}' returned no rows.")
                    continue

                lowered = frame.fillna("").astype(str).agg(" ".join, axis=1).str.lower()
                mask = lowered.apply(lambda value: any(keyword in value for keyword in keywords))
                filtered = frame[mask].reset_index(drop=True)
                if filtered.empty:
                    warnings.append(
                        f"News provider '{candidate}' returned rows, but none matched the conflict keywords."
                    )
                    continue
                return OpenBBFetchResult(frame=filtered, warnings=warnings)
            except Exception as exc:  # pragma: no cover - depends on provider state
                warnings.append(f"News provider '{candidate}' failed: {exc}")

        warnings.append("All configured news providers failed or returned no relevant rows.")
        return OpenBBFetchResult(frame=pd.DataFrame(), warnings=warnings)
