"""Service days in Adelaide, without a time zone database.

A service day is a date written yyyymmdd, as an integer. Its zero is "noon minus
twelve hours" in Australia/Adelaide: the moment timetable times are counted
from. That is local midnight on every day but the two a year when the clocks
change.

South Australia is on UTC+9:30, and on UTC+10:30 from the first Sunday of
October to the first Sunday of April. The clocks change at 2 am and 3 am, so
which offset holds at noon depends on the date alone. The rule is written out
here so the result does not depend on the machine's tz data; a test checks it
against that data where it is installed.
"""

import calendar
import datetime

STANDARD_OFFSET = 9 * 3600 + 1800
DAYLIGHT_OFFSET = STANDARD_OFFSET + 3600


def service_day_zero(day: int) -> int:
    """Unix seconds of the zero of a service day."""
    date = _date(day)
    return calendar.timegm((date.year, date.month, date.day, 0, 0, 0)) - _offset_at_noon(date)


def service_day_at(unix: float) -> int:
    """The date in Adelaide at this moment, as a service day."""
    return _day((datetime.datetime(1970, 1, 1) + datetime.timedelta(seconds=unix + _offset_at(unix))).date())


def add_days(day: int, count: int) -> int:
    return _day(_date(day) + datetime.timedelta(days=count))


def _offset_at_noon(date: datetime.date) -> int:
    daylight = date >= _first_sunday(date.year, 10) or date < _first_sunday(date.year, 4)
    return DAYLIGHT_OFFSET if daylight else STANDARD_OFFSET


def _offset_at(unix: float) -> int:
    year = (datetime.datetime(1970, 1, 1) + datetime.timedelta(seconds=unix)).year
    # Both changes happen at 16:30 UTC on the Saturday before the first Sunday.
    starts = _midnight(_first_sunday(year, 10)) - 7 * 3600 - 1800
    ends = _midnight(_first_sunday(year, 4)) - 7 * 3600 - 1800
    return DAYLIGHT_OFFSET if unix >= starts or unix < ends else STANDARD_OFFSET


def _first_sunday(year: int, month: int) -> datetime.date:
    first = datetime.date(year, month, 1)
    return first + datetime.timedelta(days=(6 - first.weekday()) % 7)


def _midnight(date: datetime.date) -> int:
    return calendar.timegm((date.year, date.month, date.day, 0, 0, 0))


def _date(day: int) -> datetime.date:
    return datetime.date(day // 10000, day // 100 % 100, day % 100)


def _day(date: datetime.date) -> int:
    return date.year * 10000 + date.month * 100 + date.day
