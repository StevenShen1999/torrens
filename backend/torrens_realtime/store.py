"""The table that holds the latest copy of each feed.

One DynamoDB table, one item per key. The key attribute is `feed`.

    a feed item   feed (S), body (B, gzip-compressed JSON), fetched_at (N)
    a lease item  feed (S), until (N)

The rest of the code talks to the Store interface, so tests use an in-memory
one and never need AWS or boto3.
"""

import logging
from typing import NamedTuple, Protocol

BATCH_WRITE_ITEMS = 25  # DynamoDB's limit for one BatchWriteItem
BATCH_ROUNDS = 4  # how often a batch is sent again for the items DynamoDB left out


class StoreError(OSError):
    """The table could not be read or written."""


class Record(NamedTuple):
    body: bytes
    fetched_at: float  # Unix seconds: when the body was fetched from upstream


class Store(Protocol):
    def read(self, keys: list[str]) -> dict[str, Record]:
        """The records under these keys. A key with nothing stored is absent
        from the result. Raises StoreError."""

    def write(self, records: dict[str, Record]) -> None:
        """Replaces the records under these keys. Raises StoreError."""

    def take_lease(self, key: str, now: float, until: float) -> bool:
        """Takes the lease under `key` until `until`, unless someone holds one
        that has not run out at `now`. True when taken. Raises StoreError."""


class DynamoStore:
    """The Store on DynamoDB. boto3 comes with the Lambda runtime; it is imported
    only when the first request needs the table, and is never packaged."""

    def __init__(self, table: str, client=None):
        self._table = table
        self._client = client

    def read(self, keys: list[str]) -> dict[str, Record]:
        if not keys:
            return {}
        try:
            if len(keys) == 1:
                reply = self._dynamo().get_item(TableName=self._table, Key=_key(keys[0]), ConsistentRead=False)
                items = [reply["Item"]] if "Item" in reply else []
            else:
                items = self._batch_get(keys)
            return {item["feed"]["S"]: _record(item) for item in items}
        except StoreError:
            raise
        except Exception as error:
            raise StoreError(f"reading the table: {type(error).__name__}") from error

    def write(self, records: dict[str, Record]) -> None:
        items = [_item(key, record) for key, record in records.items()]
        try:
            if len(items) == 1:
                self._dynamo().put_item(TableName=self._table, Item=items[0])
            else:
                for start in range(0, len(items), BATCH_WRITE_ITEMS):
                    self._batch_write(items[start : start + BATCH_WRITE_ITEMS])
        except StoreError:
            raise
        except Exception as error:
            raise StoreError(f"writing the table: {type(error).__name__}") from error

    def take_lease(self, key: str, now: float, until: float) -> bool:
        try:
            self._dynamo().put_item(
                TableName=self._table,
                Item={"feed": {"S": key}, "until": {"N": _number(until)}},
                ConditionExpression="attribute_not_exists(#until) OR #until <= :now",
                ExpressionAttributeNames={"#until": "until"},
                ExpressionAttributeValues={":now": {"N": _number(now)}},
            )
        except Exception as error:
            if _error_code(error) == "ConditionalCheckFailedException":
                return False  # someone else holds it
            raise StoreError(f"taking the lease: {type(error).__name__}") from error
        return True

    def _batch_get(self, keys: list[str]) -> list[dict]:
        request = {self._table: {"Keys": [_key(key) for key in keys], "ConsistentRead": False}}
        items: list[dict] = []
        for _ in range(BATCH_ROUNDS):
            reply = self._dynamo().batch_get_item(RequestItems=request)
            items += reply.get("Responses", {}).get(self._table, [])
            request = reply.get("UnprocessedKeys") or {}
            if not request:
                return items
        raise StoreError("reading the table: DynamoDB kept leaving keys out")

    def _batch_write(self, items: list[dict]) -> None:
        request = {self._table: [{"PutRequest": {"Item": item}} for item in items]}
        for _ in range(BATCH_ROUNDS):
            reply = self._dynamo().batch_write_item(RequestItems=request)
            request = reply.get("UnprocessedItems") or {}
            if not request:
                return
        raise StoreError("writing the table: DynamoDB kept leaving items out")

    def _dynamo(self):
        if self._client is None:
            self._client = dynamo_client()
        return self._client


_shared_client = None


def dynamo_client():
    """The DynamoDB client of this copy of the function, made on first use and
    shared by both tables."""
    global _shared_client
    if _shared_client is None:
        import boto3  # provided by the Lambda runtime
        from botocore.config import Config

        # Each function writes one JSON line per run. botocore would add its
        # own at INFO, such as "Found credentials in environment variables."
        for name in ("boto3", "botocore"):
            logging.getLogger(name).setLevel(logging.WARNING)
        # Short timeouts: a request should fail over to the copy in memory
        # well inside the function's own 15 seconds.
        config = Config(connect_timeout=1, read_timeout=2, retries={"max_attempts": 3, "mode": "standard"})
        _shared_client = boto3.client("dynamodb", config=config)
    return _shared_client


def _key(key: str) -> dict:
    return {"feed": {"S": key}}


def _item(key: str, record: Record) -> dict:
    return {"feed": {"S": key}, "body": {"B": record.body}, "fetched_at": {"N": _number(record.fetched_at)}}


def _record(item: dict) -> Record:
    return Record(bytes(item["body"]["B"]), float(item["fetched_at"]["N"]))


def _number(value: float) -> str:
    return format(value, ".3f")


def _error_code(error: Exception) -> str | None:
    """The AWS error code of a botocore ClientError, read without importing botocore."""
    response = getattr(error, "response", None)
    if isinstance(response, dict):
        return (response.get("Error") or {}).get("Code")
    return None
