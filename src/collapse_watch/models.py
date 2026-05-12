from __future__ import annotations

from dataclasses import asdict, dataclass, field
from datetime import date


@dataclass
class ComponentScore:
    name: str
    score: float
    summary: str
    metrics: dict[str, float | int | str | None] = field(default_factory=dict)


@dataclass
class RiskReport:
    generated_on: date
    total_score: float
    level: str
    headline: str
    components: list[ComponentScore]
    warnings: list[str] = field(default_factory=list)

    def to_dict(self) -> dict:
        return asdict(self)
