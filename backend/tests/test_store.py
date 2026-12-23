"""DynamoStore against a stand-in for the boto3 client: what it asks DynamoDB
for, and what it makes of the replies. No boto3, no AWS."""

import logging
import sys
import types
import unittest
from unittest import mock

from torrens_realtime.store import BATCH_ROUNDS, DynamoStore, Record, StoreError


class ClientError(Exception):
    """Shaped like botocore's ClientError."""

    def __init__(self, code: str):
        super().__init__(code)
        self.response = {"Error": {"Code": code, "Message": "..."}}


class FakeDynamo:
    def __init__(self):
        self.calls: list[tuple[str, dict]] = []
        self.replies: dict[str, list] = {}

    def _reply(self, name: str, kwargs: dict):
        self.calls.append((name, kwargs))
        queue = self.replies.get(name, [])
        reply = queue.pop(0) if queue else {}
        if isinstance(reply, Exception):
            raise reply
        return reply

    def get_item(self, **kwargs):
        return self._reply("get_item", kwargs)

    def batch_get_item(self, **kwargs):
        return self._reply("batch_get_item", kwargs)

    def put_item(self, **kwargs):
        return self._reply("put_item", kwargs)

    def batch_write_item(self, **kwargs):
        return self._reply("batch_write_item", kwargs)


def item(key: str, body: bytes, fetched_at: str = "1800000000.250") -> dict:
    return {"feed": {"S": key}, "body": {"B": body}, "fetched_at": {"N": fetched_at}}


class DynamoStoreTests(unittest.TestCase):
    def setUp(self):
        self.dynamo = FakeDynamo()
        self.store = DynamoStore("feeds-table", client=self.dynamo)

    def test_never_imports_boto3_when_given_a_client(self):
        self.store.read(["version"])

        self.assertNotIn("boto3", sys.modules)

    def test_reads_one_key_with_an_eventually_consistent_get(self):
        self.dynamo.replies["get_item"] = [{"Item": item("version", b"1734")}]

        records = self.store.read(["version"])

        self.assertEqual(records, {"version": Record(b"1734", 1800000000.25)})
        self.assertEqual(
            self.dynamo.calls,
            [("get_item", {"TableName": "feeds-table", "Key": {"feed": {"S": "version"}}, "ConsistentRead": False})],
        )

    def test_a_key_with_nothing_stored_is_absent(self):
        self.assertEqual(self.store.read(["version"]), {})
        self.dynamo.replies["batch_get_item"] = [{"Responses": {"feeds-table": [item("a", b"1")]}}]
        self.assertEqual(list(self.store.read(["a", "b"])), ["a"])

    def test_no_keys_is_no_call(self):
        self.assertEqual(self.store.read([]), {})
        self.assertEqual(self.dynamo.calls, [])

    def test_reads_several_keys_in_one_batch(self):
        self.dynamo.replies["batch_get_item"] = [{"Responses": {"feeds-table": [item("b", b"2"), item("a", b"1")]}}]

        records = self.store.read(["a", "b"])

        self.assertEqual({key: record.body for key, record in records.items()}, {"a": b"1", "b": b"2"})
        self.assertEqual(
            self.dynamo.calls,
            [
                (
                    "batch_get_item",
                    {"RequestItems": {"feeds-table": {"Keys": [{"feed": {"S": "a"}}, {"feed": {"S": "b"}}], "ConsistentRead": False}}},
                )
            ],
        )

    def test_asks_again_for_keys_dynamodb_left_out(self):
        left_out = {"feeds-table": {"Keys": [{"feed": {"S": "b"}}], "ConsistentRead": False}}
        self.dynamo.replies["batch_get_item"] = [
            {"Responses": {"feeds-table": [item("a", b"1")]}, "UnprocessedKeys": left_out},
            {"Responses": {"feeds-table": [item("b", b"2")]}, "UnprocessedKeys": {}},
        ]

        self.assertEqual(sorted(self.store.read(["a", "b"])), ["a", "b"])
        self.assertEqual(self.dynamo.calls[1], ("batch_get_item", {"RequestItems": left_out}))

    def test_gives_up_when_keys_keep_being_left_out(self):
        left_out = {"feeds-table": {"Keys": [{"feed": {"S": "b"}}]}}
        self.dynamo.replies["batch_get_item"] = [{"UnprocessedKeys": left_out}] * (BATCH_ROUNDS + 2)

        with self.assertRaises(StoreError):
            self.store.read(["a", "b"])
        self.assertEqual(len(self.dynamo.calls), BATCH_ROUNDS)

    def test_a_body_may_arrive_as_any_bytes_like_object(self):
        self.dynamo.replies["get_item"] = [{"Item": item("version", bytearray(b"1734"))}]

        self.assertEqual(self.store.read(["version"])["version"].body, b"1734")

    def test_writes_one_record_with_a_put(self):
        self.store.write({"version": Record(b"1734", 1800000000.25)})

        self.assertEqual(
            self.dynamo.calls, [("put_item", {"TableName": "feeds-table", "Item": item("version", b"1734")})]
        )

    def test_writes_many_records_in_batches_of_25(self):
        records = {f"shard.{n:02d}": Record(bytes([n]), 1800000000.25) for n in range(32)}

        self.store.write(records)

        sizes = [len(kwargs["RequestItems"]["feeds-table"]) for name, kwargs in self.dynamo.calls]
        self.assertEqual([name for name, _ in self.dynamo.calls], ["batch_write_item", "batch_write_item"])
        self.assertEqual(sizes, [25, 7])
        first = self.dynamo.calls[0][1]["RequestItems"]["feeds-table"][0]
        self.assertEqual(first, {"PutRequest": {"Item": item("shard.00", b"\x00")}})

    def test_sends_again_the_items_dynamodb_left_out(self):
        left_out = {"feeds-table": [{"PutRequest": {"Item": item("b", b"2")}}]}
        self.dynamo.replies["batch_write_item"] = [{"UnprocessedItems": left_out}, {"UnprocessedItems": {}}]

        self.store.write({"a": Record(b"1", 1.0), "b": Record(b"2", 1.0)})

        self.assertEqual(self.dynamo.calls[1], ("batch_write_item", {"RequestItems": left_out}))

    def test_gives_up_when_items_keep_being_left_out(self):
        left_out = {"feeds-table": [{"PutRequest": {"Item": item("b", b"2")}}]}
        self.dynamo.replies["batch_write_item"] = [{"UnprocessedItems": left_out}] * (BATCH_ROUNDS + 2)

        with self.assertRaises(StoreError):
            self.store.write({"a": Record(b"1", 1.0), "b": Record(b"2", 1.0)})

    def test_takes_a_lease_with_a_conditional_put(self):
        self.assertIs(self.store.take_lease("vehicle_positions.lease", 1800000000.0, 1800000010.0), True)

        self.assertEqual(
            self.dynamo.calls,
            [
                (
                    "put_item",
                    {
                        "TableName": "feeds-table",
                        "Item": {"feed": {"S": "vehicle_positions.lease"}, "until": {"N": "1800000010.000"}},
                        "ConditionExpression": "attribute_not_exists(#until) OR #until <= :now",
                        "ExpressionAttributeNames": {"#until": "until"},
                        "ExpressionAttributeValues": {":now": {"N": "1800000000.000"}},
                    },
                )
            ],
        )

    def test_a_lease_someone_else_holds_is_not_taken(self):
        self.dynamo.replies["put_item"] = [ClientError("ConditionalCheckFailedException")]

        self.assertIs(self.store.take_lease("vehicle_positions.lease", 1.0, 11.0), False)

    def test_every_other_failure_is_a_store_error(self):
        failures = [ClientError("ProvisionedThroughputExceededException"), ClientError("AccessDeniedException"), TimeoutError("read timed out"), KeyError("Item")]
        for failure in failures:
            with self.subTest(failure=failure):
                for name, call in (
                    ("get_item", lambda: self.store.read(["a"])),
                    ("batch_get_item", lambda: self.store.read(["a", "b"])),
                    ("put_item", lambda: self.store.write({"a": Record(b"1", 1.0)})),
                    ("batch_write_item", lambda: self.store.write({"a": Record(b"1", 1.0), "b": Record(b"2", 1.0)})),
                    ("put_item", lambda: self.store.take_lease("lease", 1.0, 11.0)),
                ):
                    self.dynamo.replies[name] = [failure]
                    with self.assertRaises(StoreError):
                        call()

    def test_a_reply_that_is_not_an_item_is_a_store_error(self):
        self.dynamo.replies["get_item"] = [{"Item": {"feed": {"S": "version"}}}]

        with self.assertRaises(StoreError):
            self.store.read(["version"])


class OwnClientTests(unittest.TestCase):
    """What DynamoStore does when it has to make its own client, with stand-ins
    for the boto3 and botocore modules the Lambda runtime provides."""

    def setUp(self):
        self.dynamo = FakeDynamo()
        self.made: list[tuple] = []

        def client(service, config=None):
            # botocore logs this at INFO whenever a client is made on Lambda.
            logging.getLogger("botocore.credentials").info("Found credentials in environment variables.")
            self.made.append((service, config))
            return self.dynamo

        boto3 = types.ModuleType("boto3")
        boto3.client = client
        botocore = types.ModuleType("botocore")
        config = types.ModuleType("botocore.config")
        config.Config = lambda **settings: settings
        botocore.config = config
        patch = mock.patch.dict(sys.modules, {"boto3": boto3, "botocore": botocore, "botocore.config": config})
        patch.start()
        self.addCleanup(patch.stop)
        for name in ("boto3", "botocore"):
            logger = logging.getLogger(name)
            self.addCleanup(logger.setLevel, logger.level)
            logger.setLevel(logging.NOTSET)
        # Each test starts as a new copy of the function, with no client made yet.
        import torrens_realtime.store as store_module

        self.addCleanup(setattr, store_module, "_shared_client", None)
        store_module._shared_client = None

    def test_makes_one_client_on_first_use_with_short_timeouts(self):
        store = DynamoStore("feeds-table")
        self.assertEqual(self.made, [])  # nothing until the table is needed

        store.read(["version"])
        store.read(["version"])

        self.assertEqual(len(self.made), 1)
        service, config = self.made[0]
        self.assertEqual(service, "dynamodb")
        self.assertEqual(config, {"connect_timeout": 1, "read_timeout": 2, "retries": {"max_attempts": 3, "mode": "standard"}})
        self.assertEqual(len(self.dynamo.calls), 2)

    def test_keeps_the_aws_libraries_info_lines_out_of_the_log(self):
        with self.assertLogs(level=logging.INFO) as captured:
            logging.getLogger("torrens").info("so the log is not empty")
            DynamoStore("feeds-table").read(["version"])

        self.assertEqual([record.name for record in captured.records], ["torrens"])
        self.assertEqual(logging.getLogger("boto3").level, logging.WARNING)
        self.assertEqual(logging.getLogger("botocore").level, logging.WARNING)

    def test_their_warnings_still_get_through(self):
        DynamoStore("feeds-table").read(["version"])

        with self.assertLogs(level=logging.INFO) as captured:
            logging.getLogger("botocore.credentials").warning("Credentials are about to expire")

        self.assertEqual([record.getMessage() for record in captured.records], ["Credentials are about to expire"])


if __name__ == "__main__":
    unittest.main()
