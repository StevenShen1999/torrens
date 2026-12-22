"""Decide whether a compiled bundle is fit to publish.

A bad release replaces a good timetable on every device, so a bundle that
looks wrong is refused and the previous release stays in place.
"""

from __future__ import annotations

import sqlite3
from contextlib import closing
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

from .compile import CompileStats

ADELAIDE = ZoneInfo("Australia/Adelaide")
DEFAULT_MAX_TRIP_DROP = 0.30
DAYS_AHEAD = 7  # a bundle with nothing running this soon is not worth installing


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


def _previous_count(previous_manifest: dict | None, name: str) -> int | None:
    """A count from the last release's stats, if its manifest recorded one."""
    stats = (previous_manifest or {}).get("stats")
    count = stats.get(name) if isinstance(stats, dict) else None
    return count if isinstance(count, int) and not isinstance(count, bool) and count > 0 else None


def _yyyymmdd(day: date) -> int:
    return int(day.strftime("%Y%m%d"))


_RUNS_ON = """
SELECT EXISTS (
    SELECT 1 FROM trip t
    WHERE (t.service IN (SELECT id FROM service WHERE start <= :day AND "end" >= :day AND (days >> :weekday) & 1)
           AND t.service NOT IN (SELECT service_id FROM service_exception WHERE date = :day AND type = 2))
       OR t.service IN (SELECT service_id FROM service_exception WHERE date = :day AND type = 1))
"""


def find_bundle_problems(bundle_path: Path | str, *, today: date) -> list[str]:
    """Problems that only the bundle's own rows show: rows that point at nothing,
    and a timetable in which nothing runs soon."""
    problems = []
    with closing(sqlite3.connect(bundle_path)) as db:

        def count(sql: str) -> int:
            return db.execute(sql).fetchone()[0]

        never = count(
            "SELECT COUNT(*) FROM trip t WHERE NOT EXISTS (SELECT 1 FROM service s WHERE s.id = t.service AND s.days <> 0) "
            "AND NOT EXISTS (SELECT 1 FROM service_exception e WHERE e.service_id = t.service AND e.type = 1)"
        )
        trips = count("SELECT COUNT(*) FROM trip")
        if trips and never == trips:
            problems.append("no trip has a service that ever runs (is the calendar empty?)")
        lost_stops = count("SELECT COUNT(*) FROM pattern_stop p WHERE NOT EXISTS (SELECT 1 FROM stop s WHERE s.id = p.stop_id)")
        if lost_stops:
            problems.append(f"{lost_stops} stop calls refer to a stop that is not in the bundle")
        lost_routes = count("SELECT COUNT(*) FROM trip t WHERE NOT EXISTS (SELECT 1 FROM route r WHERE r.id = t.route)")
        if lost_routes:
            problems.append(f"{lost_routes} trips refer to a route that is not in the bundle")
        if trips and not problems:
            days = [today + timedelta(days=offset) for offset in range(DAYS_AHEAD)]
            if not any(db.execute(_RUNS_ON, {"day": _yyyymmdd(day), "weekday": day.weekday()}).fetchone()[0] for day in days):
                problems.append(f"no trip runs in the {DAYS_AHEAD} days from {today.isoformat()}")
    return problems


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
    if stats.feed_end < _yyyymmdd(today):
        problems.append(f"the feed ended on {iso_date(stats.feed_end)}, before today in Adelaide ({today.isoformat()})")
    if stats.feed_start > _yyyymmdd(today):
        problems.append(f"the feed starts on {iso_date(stats.feed_start)}, after today in Adelaide ({today.isoformat()})")
    # The one limit covers trips, stops and routes: losing most of any of them
    # at once is more likely a broken feed than a real timetable change.
    for name, now in (("trips", stats.trips), ("stops", stats.stops), ("routes", stats.routes)):
        before = _previous_count(previous_manifest, name)
        if before is not None:
            drop = (before - now) / before
            if drop > max_trip_drop:
                problems.append(
                    f"{name} dropped by {drop:.1%} since the previous release ({before} to {now}); the limit is {max_trip_drop:.1%}"
                )
    return problems


def validate(
    stats: CompileStats,
    *,
    today: date,
    previous_manifest: dict | None = None,
    max_trip_drop: float = DEFAULT_MAX_TRIP_DROP,
    bundle_path: Path | str | None = None,
) -> None:
    """Raise ValidationError unless the bundle is fit to publish.

    With bundle_path, the bundle's rows are checked too.
    """
    problems = find_problems(stats, today=today, previous_manifest=previous_manifest, max_trip_drop=max_trip_drop)
    if bundle_path is not None and stats.trips and stats.stops:
        problems += find_bundle_problems(bundle_path, today=today)
    if problems:
        raise ValidationError(problems)
