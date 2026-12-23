import unittest

from tests.bundle import DAY, T, ZERO
from tests.test_store import ClientError, FakeDynamo
from torrens_realtime.history import (
    KEEP_DAYS,
    DayRecord,
    DynamoHistory,
    expires_at,
    merged,
    pack_stops,
    unpack_stops,
)
from torrens_realtime.store import StoreError

RECORD = DayRecord("5001", DAY, 1734, "GAW", {0: (100, 45), 1: (101, -30), 4: (104, 600)})


class QueryingDynamo(FakeDynamo):
    def query(self, **kwargs):
        return self._reply("query", kwargs)


def item(record: DayRecord = RECORD) -> dict:
    return {
        "trip": {"S": record.trip_id},
        "day": {"N": str(record.day)},
        "feed": {"N": str(record.feed)},
        "route": {"S": record.route},
        "stops": {"B": pack_stops(record.stops)},
        "expires": {"N": str(expires_at(record.day))},
    }


class PackingTests(unittest.TestCase):
    def test_stops_come_back_exactly_as_they_went_in(self):
        cases = [
            {},
            {0: (100, 0)},
            {0: (6692, 45), 1: (6737, -45), 2: (6707, 0)},
            {14: (6702, 125), 15: (6683, -3), 177: (103583, 612)},  # a gap, a long pattern, a large stop id
            {0: (1, 10800), 1: (2, -10800), 2: (3, 10801), 3: (4, -10801)},
            {seq: (300 + seq, seq * 7 - 100) for seq in range(178)},
        ]
        for stops in cases:
            with self.subTest(stops=len(stops)):
                self.assertEqual(unpack_stops(pack_stops(stops)), stops)

    def test_a_stop_takes_about_six_bytes(self):
        typical = {seq: (6600 + seq, 95 + seq * 3) for seq in range(38)}  # delays of a minute or two
        long = {seq: (103000 + seq, 700 - seq) for seq in range(83)}

        self.assertEqual(len(pack_stops(typical)), 38 * 5)
        self.assertEqual(len(pack_stops(long)), 83 * 6)

    def test_malformed_bytes_are_a_value_error(self):
        whole = pack_stops({0: (6692, 45), 1: (6737, -45)})
        for packed in (whole[:-1], whole[:1], b"\x80", b"\xff" * 12, whole + b"\x00"):
            with self.subTest(packed=packed):
                with self.assertRaises(ValueError):
                    unpack_stops(packed)

    def test_expires_366_days_after_the_service_day(self):
        self.assertEqual(KEEP_DAYS, 366)
        self.assertEqual(expires_at(DAY), ZERO + 366 * 86400)
        self.assertEqual(expires_at(DAY) - T, 366 * 86400 - 66_600)
        self.assertEqual(expires_at(20261004), 1791034200 + 366 * 86400)  # the day the clocks go forward


class MergeTests(unittest.TestCase):
    def test_a_trip_recorded_again_keeps_both_parts(self):
        earlier = DayRecord("5001", DAY, 1734, "GAW", {0: (100, 45), 1: (101, 50)})
        later = DayRecord("5001", DAY, 1734, "GAW", {3: (103, 70), 4: (104, 80)})

        self.assertEqual(merged(earlier, later).stops, {0: (100, 45), 1: (101, 50), 3: (103, 70), 4: (104, 80)})

    def test_a_stop_recorded_twice_keeps_the_later_delay(self):
        earlier = DayRecord("5001", DAY, 1734, "GAW", {0: (100, 45), 1: (101, 50)})
        later = DayRecord("5001", DAY, 1734, "GAW", {1: (101, 95), 2: (102, 60)})

        self.assertEqual(merged(earlier, later).stops, {0: (100, 45), 1: (101, 95), 2: (102, 60)})

    def test_another_feed_version_replaces_the_record(self):
        earlier = DayRecord("5001", DAY, 1734, "GAW", {0: (100, 45), 1: (101, 50)})
        later = DayRecord("5001", DAY, 1735, "GLNELG", {0: (200, 10)})

        self.assertEqual(merged(earlier, later), later)


class DynamoHistoryTests(unittest.TestCase):
    def setUp(self):
        self.dynamo = QueryingDynamo()
        self.history = DynamoHistory("history-table", client=self.dynamo)

    def test_adds_a_record_only_if_the_trip_has_none_for_that_day(self):
        self.assertIs(self.history.add(RECORD), True)

        self.assertEqual(
            self.dynamo.calls,
            [("put_item", {"TableName": "history-table", "Item": item(), "ConditionExpression": "attribute_not_exists(trip)"})],
        )

    def test_says_so_when_a_record_is_already_there(self):
        self.dynamo.replies["put_item"] = [ClientError("ConditionalCheckFailedException")]

        self.assertIs(self.history.add(RECORD), False)

    def test_the_item_carries_the_time_it_may_be_deleted(self):
        self.history.add(RECORD)

        stored = self.dynamo.calls[0][1]["Item"]
        self.assertEqual(stored["expires"], {"N": str(ZERO + 366 * 86400)})
        self.assertEqual(set(stored), {"trip", "day", "feed", "route", "stops", "expires"})

    def test_gets_one_record_with_a_consistent_read(self):
        self.dynamo.replies["get_item"] = [{"Item": item()}, {}]

        self.assertEqual(self.history.get("5001", DAY), RECORD)
        self.assertIsNone(self.history.get("5001", DAY))
        self.assertEqual(
            self.dynamo.calls[0],
            ("get_item", {"TableName": "history-table", "Key": {"trip": {"S": "5001"}, "day": {"N": str(DAY)}}, "ConsistentRead": True}),
        )

    def test_replaces_a_record_whatever_is_there(self):
        self.history.replace(RECORD)

        self.assertEqual(self.dynamo.calls, [("put_item", {"TableName": "history-table", "Item": item()})])

    def test_one_query_gives_a_trips_days_newest_first(self):
        newer = RECORD._replace(day=DAY, stops={0: (100, 5)})
        older = RECORD._replace(day=20270110)
        self.dynamo.replies["query"] = [{"Items": [item(newer), item(older)]}]

        records = self.history.since("5001", 20261219)

        self.assertEqual(records, [newer, older])
        self.assertEqual(
            self.dynamo.calls,
            [
                (
                    "query",
                    {
                        "TableName": "history-table",
                        "KeyConditionExpression": "trip = :trip AND #day >= :first",
                        "ExpressionAttributeNames": {"#day": "day"},
                        "ExpressionAttributeValues": {":trip": {"S": "5001"}, ":first": {"N": "20261219"}},
                        "ScanIndexForward": False,
                        "ConsistentRead": False,
                    },
                )
            ],
        )

    def test_a_trip_with_nothing_recorded_is_an_empty_list(self):
        self.assertEqual(self.history.since("5001", 20261219), [])

    def test_follows_a_reply_that_comes_in_pages(self):
        first, second = RECORD, RECORD._replace(day=20270110)
        key = {"trip": {"S": "5001"}, "day": {"N": str(DAY)}}
        self.dynamo.replies["query"] = [{"Items": [item(first)], "LastEvaluatedKey": key}, {"Items": [item(second)]}]

        self.assertEqual(self.history.since("5001", 20261219), [first, second])
        self.assertEqual(self.dynamo.calls[1][1]["ExclusiveStartKey"], key)

    def test_every_failure_is_a_store_error(self):
        for failure in (ClientError("ProvisionedThroughputExceededException"), ClientError("AccessDeniedException"), TimeoutError("timed out")):
            for name, call in (
                ("put_item", lambda: self.history.add(RECORD)),
                ("put_item", lambda: self.history.replace(RECORD)),
                ("get_item", lambda: self.history.get("5001", DAY)),
                ("query", lambda: self.history.since("5001", DAY)),
            ):
                with self.subTest(failure=failure, call=name):
                    self.dynamo.replies[name] = [failure]
                    with self.assertRaises(StoreError):
                        call()

    def test_an_item_that_does_not_unpack_is_a_store_error(self):
        broken = item() | {"stops": {"B": b"\x80"}}
        self.dynamo.replies["query"] = [{"Items": [broken]}]
        self.dynamo.replies["get_item"] = [{"Item": broken}]

        with self.assertRaises(StoreError):
            self.history.since("5001", DAY)
        with self.assertRaises(StoreError):
            self.history.get("5001", DAY)


if __name__ == "__main__":
    unittest.main()
