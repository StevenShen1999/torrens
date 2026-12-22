"""Decide whether a compiled bundle is fit to publish.

A bad release replaces a good timetable on every device, so a bundle that
looks wrong is refused and the previous release stays in place.
"""

from __future__ import annotations

from datetime import date, datetime, timezone
from zoneinfo import ZoneInfo

from .compile import CompileStats

ADELAIDE = ZoneInfo("Australia/Adelaide")
DEFAULT_MAX_TRIP_DROP = 0.30


class ValidationError(Exception):
    """The bundle must not be published. `problems` lists every reason."""

    def __init__(self, problems: list[str]):
        super().__init__("; ".join(problems))
        self.problems = problems


def adelaide_today(now: datetime | None = None) -> date:
    """Today's date in Adelaide. `now` must be timezone-aware."""
    return (now or datetime.now(timezone.utc)).astimezone(ADELAIDE).date()


def iso_date(yyyymmdd: int) -> str:
    """20270104 to '2027-01-04'."""
    return f"{yyyymmdd // 10000:04d}-{yyyymmdd // 100 % 100:02d}-{yyyymmdd % 100:02d}"


def _previous_trips(previous_manifest: dict | None) -> int | None:
    """The trip count of the last release, if its manifest recorded one."""
    stats = (previous_manifest or {}).get("stats")
    trips = stats.get("trips") if isinstance(stats, dict) else None
    return trips if isinstance(trips, int) and not isinstance(trips, bool) and trips > 0 else None


def find_problems(
    stats: CompileStats,
    *,
    today: date,
    previous_manifest: dict | None = None,
    max_trip_drop: float = DEFAULT_MAX_TRIP_DROP,
) -> list[str]:
    """Every reason not to publish the bundle described by stats. Empty means go."""
    problems = []
    if stats.trips == 0:
        problems.append("the bundle has no trips")
    if stats.stops == 0:
        problems.append("the bundle has no stops")
    if stats.feed_end < int(today.strftime("%Y%m%d")):
        problems.append(f"the feed ended on {iso_date(stats.feed_end)}, before today in Adelaide ({today.isoformat()})")
    previous_trips = _previous_trips(previous_manifest)
    if previous_trips is not None:
        drop = (previous_trips - stats.trips) / previous_trips
        if drop > max_trip_drop:
            problems.append(
                f"trips dropped by {drop:.1%} since the previous release "
                f"({previous_trips} to {stats.trips}); the limit is {max_trip_drop:.1%}"
            )
    return problems


def validate(
    stats: CompileStats,
    *,
    today: date,
    previous_manifest: dict | None = None,
    max_trip_drop: float = DEFAULT_MAX_TRIP_DROP,
) -> None:
    """Raise ValidationError unless the bundle is fit to publish."""
    problems = find_problems(stats, today=today, previous_manifest=previous_manifest, max_trip_drop=max_trip_drop)
    if problems:
        raise ValidationError(problems)
