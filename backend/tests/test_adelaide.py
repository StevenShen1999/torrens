import calendar
import datetime
import unittest

from torrens_realtime.adelaide import add_days, service_day_at, service_day_zero


def utc(year, month, day, hour=0, minute=0, second=0) -> int:
    return calendar.timegm((year, month, day, hour, minute, second))


class ServiceDayTests(unittest.TestCase):
    def test_the_zero_of_a_day_is_local_midnight_in_summer_and_in_winter(self):
        # 15 January: daylight time, UTC+10:30. 15 July: standard time, UTC+9:30.
        self.assertEqual(service_day_zero(20270115), utc(2027, 1, 14, 13, 30))
        self.assertEqual(service_day_zero(20270715), utc(2027, 7, 14, 14, 30))

    def test_on_the_day_the_clocks_go_forward_the_zero_is_noon_minus_twelve_hours(self):
        # Sunday 4 October 2026: 2 am becomes 3 am, so noon is 01:30 UTC and the
        # day's zero is an hour before local midnight.
        self.assertEqual(service_day_zero(20261004), utc(2026, 10, 4, 1, 30) - 12 * 3600)
        self.assertEqual(service_day_zero(20261004), utc(2026, 10, 3, 13, 30))
        self.assertEqual(service_day_zero(20261003), utc(2026, 10, 2, 14, 30))  # the day before: still standard
        self.assertEqual(service_day_zero(20261005), utc(2026, 10, 4, 13, 30))

    def test_on_the_day_the_clocks_go_back_the_zero_is_noon_minus_twelve_hours(self):
        # Sunday 4 April 2027: 3 am becomes 2 am, so noon is 02:30 UTC and the
        # day's zero is an hour after local midnight.
        self.assertEqual(service_day_zero(20270404), utc(2027, 4, 4, 2, 30) - 12 * 3600)
        self.assertEqual(service_day_zero(20270403), utc(2027, 4, 2, 13, 30))
        self.assertEqual(service_day_zero(20270405), utc(2027, 4, 4, 14, 30))

    def test_the_date_in_adelaide_at_a_moment(self):
        self.assertEqual(service_day_at(1_800_000_000), 20270115)  # 18:30 on the 15th
        self.assertEqual(service_day_at(utc(2027, 1, 15, 13, 29, 59)), 20270115)  # 23:59:59
        self.assertEqual(service_day_at(utc(2027, 1, 15, 13, 30)), 20270116)  # midnight
        self.assertEqual(service_day_at(utc(2027, 7, 15, 14, 29, 59)), 20270715)
        self.assertEqual(service_day_at(utc(2027, 7, 15, 14, 30)), 20270716)

    def test_the_date_around_both_clock_changes(self):
        # Forward: 01:59:59 standard, then 03:00:00 daylight, one second later.
        self.assertEqual(service_day_at(utc(2026, 10, 3, 16, 29, 59)), 20261004)
        self.assertEqual(service_day_at(utc(2026, 10, 3, 14, 29, 59)), 20261003)  # 23:59:59 standard
        self.assertEqual(service_day_at(utc(2026, 10, 4, 13, 29, 59)), 20261004)  # 23:59:59 daylight
        self.assertEqual(service_day_at(utc(2026, 10, 4, 13, 30)), 20261005)
        # Back: 02:59:59 daylight, then 02:00:00 standard.
        self.assertEqual(service_day_at(utc(2027, 4, 3, 13, 29, 59)), 20270403)
        self.assertEqual(service_day_at(utc(2027, 4, 3, 13, 30)), 20270404)
        self.assertEqual(service_day_at(utc(2027, 4, 4, 14, 29, 59)), 20270404)
        self.assertEqual(service_day_at(utc(2027, 4, 4, 14, 30)), 20270405)

    def test_adding_days_crosses_months_years_and_leap_days(self):
        self.assertEqual(add_days(20270301, -1), 20270228)
        self.assertEqual(add_days(20280301, -1), 20280229)
        self.assertEqual(add_days(20261231, 1), 20270101)
        self.assertEqual(add_days(20270115, -27), 20261219)
        self.assertEqual(add_days(20270115, 0), 20270115)

    def test_agrees_with_the_systems_time_zone_data_where_there_is_any(self):
        try:
            from zoneinfo import ZoneInfo

            zone = ZoneInfo("Australia/Adelaide")
        except Exception:
            self.skipTest("this machine has no time zone data")
        date = datetime.date(2024, 1, 1)
        while date < datetime.date(2031, 1, 1):
            day = date.year * 10000 + date.month * 100 + date.day
            noon = datetime.datetime(date.year, date.month, date.day, 12, tzinfo=zone).timestamp()
            self.assertEqual(service_day_zero(day), noon - 12 * 3600, day)
            self.assertEqual(service_day_at(noon), day)
            date += datetime.timedelta(days=1)
        for moment in range(utc(2026, 9, 30), utc(2026, 10, 8), 613):
            local = datetime.datetime.fromtimestamp(moment, zone).date()
            self.assertEqual(service_day_at(moment), local.year * 10000 + local.month * 100 + local.day, moment)


if __name__ == "__main__":
    unittest.main()
