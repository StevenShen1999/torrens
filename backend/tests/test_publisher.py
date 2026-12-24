"""Starting the timetable workflow when upstream has a feed the published
timetable is not built from: when it happens, how often, and that nothing in
it can break a poll or put the token in a log."""

import io
import json
import os
import tempfile
import unittest
import urllib.error
from unittest import mock

import index
from tests import bundle, pb
from tests.bundle import T
from tests.fakes import FakeClock, FakeUpstream, MemoryHistory, MemoryStore
from torrens_realtime.publisher import (
    FAILED_WAIT_SECONDS,
    PUBLISH_KEY,
    STARTED_WAIT_SECONDS,
    WORKFLOW_URL,
    http_post,
    parameter_reader,
)
from torrens_realtime.store import Record
from torrens_realtime.timetable import MANIFEST_URL

TOKEN = "github_pat_NOT_A_REAL_TOKEN"


class FakeGitHub:
    """Stands in for the POST to GitHub: answers with a status or an error
    and keeps what it was sent."""

    def __init__(self, answer: int | Exception = 204):
        self.answer = answer
        self.requests: list[tuple[str, dict[str, str], bytes]] = []

    def __call__(self, url: str, headers: dict[str, str], body: bytes) -> int:
        self.requests.append((url, headers, body))
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer


class PublisherTestCase(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name
        self.clock = FakeClock(T - 30)
        # The published timetable is built from feed 1734.
        self.upstream = FakeUpstream(version=b"1734\n", feed=pb.feed(T - 30), alerts=pb.message(T))
        self.upstream.bodies.update(bundle.published(self.folder))
        self.store = MemoryStore()
        self.github = FakeGitHub()
        self.token: str | None | Exception = TOKEN
        self.copies = 0
        self.poller = self.new_copy()

    def read_token(self) -> str | None:
        if isinstance(self.token, Exception):
            raise self.token
        return self.token

    def new_copy(self, history: bool = True):
        """A new copy of the poller function, with its own /tmp and nothing in memory."""
        self.copies += 1
        work = os.path.join(self.folder, f"tmp{self.copies}")
        os.mkdir(work)
        environ = {"TORRENS_TABLE": "feeds", "TORRENS_WORKFLOW_TOKEN_PARAMETER": "/torrens-realtime/github-workflow-token"}
        if history:
            environ["TORRENS_HISTORY_TABLE"] = "history"
        self.asked_for: list[str] = []

        def token_for(parameter: str):
            self.asked_for.append(parameter)
            return self.read_token

        poller = index.make_poller(
            environ, fetch=self.upstream, clock=self.clock, store_for=lambda table: self.store,
            history_for=lambda table: MemoryHistory(), fetch_bundle=self.upstream, token_for=token_for, post=self.github,
        )  # fmt: skip
        poller._publisher._timetables._directory = work
        return poller

    def poll(self, after: float = 60, poller=None) -> dict:
        """One run of the poller `after` seconds on, in a minute that reads the version."""
        self.clock.advance(after)
        self.upstream.feed = pb.feed(int(self.clock.now) - 12)
        return (poller or self.poller).run(0)


class WhenTests(PublisherTestCase):
    def test_in_step_nothing_is_started_or_logged(self):
        report = self.poll()

        self.assertNotIn("publish", report)
        self.assertEqual(self.github.requests, [])
        self.assertNotIn(PUBLISH_KEY, self.store.records)

    def test_a_new_upstream_feed_starts_the_workflow(self):
        self.poll()
        self.upstream.version = b"1735\n"

        report = self.poll()

        self.assertEqual((report["publish"], report["published"], report["upstream"]), ("started", 1734, 1735))
        [(url, headers, body)] = self.github.requests
        self.assertEqual(url, WORKFLOW_URL)
        self.assertEqual(url, "https://api.github.com/repos/StevenShen1999/torrens/actions/workflows/timetable.yml/dispatches")
        self.assertEqual(json.loads(body), {"ref": "main"})
        self.assertEqual(headers["Authorization"], f"Bearer {TOKEN}")
        self.assertEqual(headers["Accept"], "application/vnd.github+json")
        self.assertTrue(headers["User-Agent"])
        self.assertEqual(self.asked_for, ["/torrens-realtime/github-workflow-token"])

    def test_the_first_run_of_a_copy_starts_it_too(self):
        # Deployed while upstream is already ahead: no need to see the change happen.
        self.upstream.version = b"1735\n"
        self.assertEqual(self.poll(poller=self.new_copy())["publish"], "started")

    def test_it_works_without_the_recorder(self):
        self.upstream.version = b"1735\n"
        self.assertEqual(self.poll(poller=self.new_copy(history=False))["publish"], "started")

    def test_an_unknown_upstream_version_starts_nothing(self):
        self.upstream.version = OSError("timed out")
        report = self.poll(poller=self.new_copy())

        self.assertNotIn("publish", report)
        self.assertEqual(self.github.requests, [])

    def test_without_a_published_timetable_nothing_is_started(self):
        # What is published cannot be read, so whether it is behind is not known.
        self.upstream.bodies[MANIFEST_URL] = OSError("HTTP Error 503")
        self.upstream.version = b"1735\n"
        report = self.poll(poller=self.new_copy())

        self.assertNotIn("publish", report)
        self.assertEqual(self.github.requests, [])

    def test_once_the_new_timetable_is_out_it_stops(self):
        self.upstream.version = b"1735\n"
        self.poll()
        self.upstream.bodies.update(bundle.published(self.folder, feed_version=1735))

        # The poller looks at the manifest every five minutes.
        reports = [self.poll() for _ in range(7)]

        self.assertEqual([r.get("publish") for r in reports[:4]], ["waiting"] * 4)
        self.assertNotIn("publish", reports[-1])
        self.assertEqual(len(self.github.requests), 1)

    def test_without_the_parameter_name_there_is_no_publisher(self):
        poller = index.make_poller(
            {"TORRENS_TABLE": "feeds"}, fetch=self.upstream, clock=self.clock, store_for=lambda table: self.store, post=self.github
        )
        self.upstream.version = b"1735\n"

        self.assertNotIn("publish", self.poll(poller=poller))
        self.assertEqual(self.github.requests, [])


class PaceTests(PublisherTestCase):
    def setUp(self):
        super().setUp()
        self.upstream.version = b"1735\n"

    def test_a_started_run_is_given_half_an_hour(self):
        self.assertEqual(self.poll()["publish"], "started")

        waited = 60.0
        while waited + 60 < STARTED_WAIT_SECONDS:
            self.assertEqual(self.poll()["publish"], "waiting")
            waited += 60
        self.assertEqual(len(self.github.requests), 1)

        # Still not published after half an hour: that run did not do it.
        self.assertEqual(self.poll(after=120)["publish"], "started")
        self.assertEqual(len(self.github.requests), 2)

    def test_a_new_copy_does_not_start_a_second_run(self):
        self.poll()
        self.assertEqual(self.store.records[PUBLISH_KEY].body, b"1735 started")

        self.assertEqual(self.poll(poller=self.new_copy())["publish"], "waiting")
        self.assertEqual(len(self.github.requests), 1)

    def test_an_attempt_that_failed_is_tried_again_after_five_minutes(self):
        self.github.answer = 502
        self.assertEqual(self.poll()["publish"], "failed: 502")
        self.assertEqual(self.poll()["publish"], "waiting")

        self.github.answer = 204
        self.assertEqual(self.poll(after=FAILED_WAIT_SECONDS)["publish"], "started")
        self.assertEqual(len(self.github.requests), 2)

    def test_a_failed_attempt_is_not_left_for_the_next_copy(self):
        self.github.answer = 401
        self.poll()
        self.assertNotIn(PUBLISH_KEY, self.store.records)

    def test_a_feed_newer_still_starts_at_once(self):
        self.poll()
        self.upstream.version = b"1736\n"

        report = self.poll()

        self.assertEqual((report["publish"], report["upstream"]), ("started", 1736))
        self.assertEqual(self.store.records[PUBLISH_KEY].body, b"1736 started")

    def test_an_attempt_recorded_in_the_future_does_not_hold_it_back_for_ever(self):
        # A clock that went back, or a record nobody understands.
        self.store.records[PUBLISH_KEY] = Record(b"1735 started", self.clock.now + 86_400)
        self.assertEqual(self.poll(poller=self.new_copy())["publish"], "started")

    def test_a_record_that_does_not_read_is_ignored(self):
        self.store.records[PUBLISH_KEY] = Record(b"\xff\xfe", self.clock.now)
        self.assertEqual(self.poll(poller=self.new_copy())["publish"], "started")


class FailureTests(PublisherTestCase):
    def setUp(self):
        super().setUp()
        self.upstream.version = b"1735\n"

    def lines(self, report: dict) -> str:
        return json.dumps(report)

    def test_without_a_token_it_says_so_and_asks_nobody(self):
        self.token = None
        report = self.poll()

        self.assertEqual(report["publish"], "no token")
        self.assertEqual(self.github.requests, [])
        # Tried again five minutes on, in case the token has been stored since.
        self.assertEqual(self.poll()["publish"], "waiting")
        self.token = TOKEN
        self.assertEqual(self.poll(after=FAILED_WAIT_SECONDS)["publish"], "started")

    def test_a_token_that_cannot_be_read_is_a_failure_in_fixed_words(self):
        self.token = RuntimeError(f"AccessDenied for {TOKEN}")
        report = self.poll()

        self.assertEqual(report["publish"], "failed: the token cannot be read")
        self.assertNotIn(TOKEN, self.lines(report))

    def test_no_answer_from_github(self):
        self.github.answer = OSError(f"timed out sending Bearer {TOKEN}")
        report = self.poll()

        self.assertEqual(report["publish"], "failed: no answer")
        self.assertNotIn(TOKEN, self.lines(report))

    def test_a_refusal_is_logged_as_its_status(self):
        for status in (401, 403, 404, 422):
            with self.subTest(status=status):
                self.github.answer = status
                self.assertEqual(self.poll(after=FAILED_WAIT_SECONDS)["publish"], f"failed: {status}")

    def test_a_bug_in_the_publisher_does_not_fail_the_poll(self):
        self.poller._publisher._start = lambda: 1 / 0
        report = self.poll()

        self.assertEqual(report["trip_updates"], "stored")
        self.assertEqual(report["publish"], "failed: ZeroDivisionError")

    def test_the_table_failing_does_not_stop_a_start(self):
        self.store.fail_reads = True
        self.store.fail_writes = True
        report = self.poll(poller=self.new_copy())
        self.assertEqual(report["publish"], "started")

    def test_a_failed_start_is_an_error_line_and_carries_no_token(self):
        self.github.answer = 401
        lines: list[str] = []
        self.clock.advance(60)
        self.upstream.feed = pb.feed(int(self.clock.now) - 12)
        index.make_poll(self.poller, log=lines.append)({}, None)

        [line] = lines
        self.assertEqual(json.loads(line)["level"], "ERROR")
        self.assertEqual(json.loads(line)["publish"], "failed: 401")
        self.assertNotIn(TOKEN, line)

    def test_a_start_is_an_info_line(self):
        lines: list[str] = []
        self.clock.advance(60)
        self.upstream.feed = pb.feed(int(self.clock.now) - 12)
        index.make_poll(self.poller, log=lines.append)({}, None)

        self.assertEqual(json.loads(lines[0])["level"], "INFO")
        self.assertNotIn(TOKEN, lines[0])


class PostTests(unittest.TestCase):
    def opened(self, result):
        return mock.patch("urllib.request.urlopen", side_effect=result if isinstance(result, Exception) else None, return_value=result)

    def test_sends_a_post_and_returns_the_status(self):
        response = mock.MagicMock()
        response.__enter__.return_value.status = 204
        with self.opened(response) as urlopen:
            status = http_post("https://api.github.com/x", {"Authorization": f"Bearer {TOKEN}"}, b"{}")

        self.assertEqual(status, 204)
        request = urlopen.call_args.args[0]
        self.assertEqual((request.get_method(), request.full_url, request.data), ("POST", "https://api.github.com/x", b"{}"))

    def test_a_refusal_is_a_status_not_an_error(self):
        refused = urllib.error.HTTPError("https://api.github.com/x", 401, "Unauthorized", {}, io.BytesIO(b"{}"))
        with self.opened(refused):
            self.assertEqual(http_post("https://api.github.com/x", {}, b"{}"), 401)

    def test_no_answer_is_an_error_without_the_request_in_it(self):
        with self.opened(urllib.error.URLError(f"cannot reach, sent Bearer {TOKEN}")):
            with self.assertRaises(OSError) as caught:
                http_post("https://api.github.com/x", {"Authorization": f"Bearer {TOKEN}"}, b"{}")

        self.assertNotIn(TOKEN, str(caught.exception))
        self.assertIsNone(caught.exception.__cause__)
        self.assertTrue(caught.exception.__suppress_context__)


class ParameterTests(unittest.TestCase):
    class Client:
        def __init__(self, value=None, error=None):
            self.value, self.error, self.calls = value, error, []

        def get_parameter(self, **arguments):
            self.calls.append(arguments)
            if self.error:
                raise self.error
            return {"Parameter": {"Value": self.value}}

    class Refused(Exception):
        def __init__(self, code):
            super().__init__(code)
            self.response = {"Error": {"Code": code}}

    def test_reads_the_decrypted_value_each_time(self):
        client = self.Client(f"  {TOKEN}\n")
        read = parameter_reader("/torrens-realtime/github-workflow-token", client)

        self.assertEqual((read(), read()), (TOKEN, TOKEN))
        self.assertEqual(client.calls, [{"Name": "/torrens-realtime/github-workflow-token", "WithDecryption": True}] * 2)

    def test_a_parameter_that_is_not_there_is_no_token(self):
        self.assertIsNone(parameter_reader("/x", self.Client(error=self.Refused("ParameterNotFound")))())

    def test_an_empty_parameter_is_no_token(self):
        self.assertIsNone(parameter_reader("/x", self.Client("  "))())

    def test_any_other_refusal_is_raised(self):
        with self.assertRaises(self.Refused):
            parameter_reader("/x", self.Client(error=self.Refused("AccessDeniedException")))()


if __name__ == "__main__":
    unittest.main()
