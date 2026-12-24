"""Runs deploy.sh against a fake `aws` command, so nothing reaches AWS."""

import json
import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import textwrap
import unittest

from torrens_realtime import hosting

BACKEND = pathlib.Path(__file__).resolve().parent.parent
DEPLOY = BACKEND / "deploy.sh"


def template() -> dict:
    return json.loads((BACKEND / "template.json").read_text(encoding="utf-8"))

# Records every call, then answers the few queries deploy.sh makes.
FAKE_AWS = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    echo "$*" >> "$FAKE_AWS_LOG"
    all_stored='{"trip_updates": "stored", "service_alerts": "stored", "version": "stored"}'
    published='{"build": "published", "published": 1735, "upstream": 1735}'
    echo "env:${AWS_ACCESS_KEY_ID:-unset}:${AWS_PROFILE:-unset}:${AWS_REGION:-unset}" >> "$FAKE_AWS_LOG"
    case "$*" in
      *"sts get-caller-identity"*) echo "${FAKE_ACCOUNT:-111122223333}" ;;
      *"describe-stacks"*"StackStatus"*) [ -n "${FAKE_STACK_STATUS:-}" ] || exit 254; echo "$FAKE_STACK_STATUS" ;;
      *"get-account-settings"*) echo "${FAKE_UNRESERVED:-1000}" ;;
      *"describe-stacks"*"PollerFunctionName"*) echo "torrens-realtime-poller" ;;
      *"describe-stacks"*"BuilderFunctionName"*) echo "torrens-realtime-builder" ;;
      *"describe-stacks"*"FunctionName"*) echo "torrens-realtime" ;;
      *"describe-stacks"*"FunctionUrl"*) echo "https://abc123.lambda-url.ap-southeast-2.on.aws/" ;;
      *"describe-stacks"*"ManifestUrl"*) echo "https://timetable.example/manifest.json" ;;
      *"update-function-code"*) echo "c2hhMjU2" ;;
      *"lambda invoke"*"torrens-realtime-builder"*)
        echo "${FAKE_BUILD_RESULT:-$published}" > "${@: -1}"
        echo "${FAKE_BUILD_ERROR:-None}" ;;
      *"lambda invoke"*)
        # The last argument is the file the result goes to.
        echo "${FAKE_POLL_RESULT:-$all_stored}" > "${@: -1}"
        echo "${FAKE_POLL_ERROR:-None}" ;;
    esac
    """
)


@unittest.skipUnless(shutil.which("bash"), "deploy.sh needs bash")
class DeployScriptTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)
        fake = self.folder / "bin" / "aws"
        fake.parent.mkdir()
        fake.write_text(FAKE_AWS)
        fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
        self.log = self.folder / "aws.log"
        self.build = self.folder / "build"

    def run_deploy(self, *args: str, **fake_env: str):
        env = {
            "PATH": f"{self.folder / 'bin'}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.folder),
            "FAKE_AWS_LOG": str(self.log),
            # Credentials and settings a shell might already hold. None may be used.
            "AWS_ACCESS_KEY_ID": "AKIAEXAMPLE",
            "AWS_SECRET_ACCESS_KEY": "example",
            "AWS_PROFILE": "work",
            "AWS_REGION": "us-east-1",
            **fake_env,
        }
        return subprocess.run(
            ["bash", str(DEPLOY), *args, *(["--build-dir", str(self.build)] if args else [])],
            capture_output=True,
            text=True,
            env=env,
            timeout=120,
        )

    def aws_calls(self) -> list[str]:
        if not self.log.exists():
            return []
        return [line for line in self.log.read_text().splitlines() if not line.startswith("env:")]

    def test_refuses_to_run_without_a_profile(self):
        result = subprocess.run(["bash", str(DEPLOY)], capture_output=True, text=True, timeout=60)

        self.assertEqual(result.returncode, 2)
        self.assertIn("usage: deploy.sh <aws-profile>", result.stderr)

    def test_refuses_an_option_where_the_profile_should_be(self):
        for args in (["--dry-run"], ["--account", "111122223333"], [""]):
            with self.subTest(args=args):
                result = self.run_deploy(*args)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(self.aws_calls(), [])

    def test_refuses_unknown_options_and_bad_values(self):
        for args in (
            ["personal", "--force"],
            ["personal", "--reserved-concurrency", "lots"],
            ["personal", "--reserved-concurrency", "-2"],
            ["personal", "--account", "1234"],
            ["personal", "--system-log-level", "TRACE"],
            ["personal", "--account"],
        ):
            with self.subTest(args=args):
                result = self.run_deploy(*args)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(self.aws_calls(), [])

    def test_a_dry_run_prints_the_commands_and_calls_nothing(self):
        result = self.run_deploy("personal", "--dry-run")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.aws_calls(), [])
        self.assertFalse(self.build.exists())
        self.assertIn("aws --profile personal --region ap-southeast-2 cloudformation deploy", result.stdout)
        self.assertIn("--parameter-overrides Mode=poller ReservedConcurrency=1 SystemLogLevel=WARN", result.stdout)
        # Every step of a real run, in its order.
        steps = [line.strip() for line in result.stdout.splitlines() if line.startswith("  ")]
        wanted = [
            "sts get-caller-identity",
            "package.py",
            "cloudformation deploy",
            "update-function-code --function-name <BuilderFunctionName output of the stack>",
            "wait function-updated --function-name <BuilderFunctionName output of the stack>",
            "invoke --function-name <BuilderFunctionName output of the stack>",
            "update-function-code --function-name <PollerFunctionName output of the stack>",
            "wait function-updated --function-name <PollerFunctionName output of the stack>",
            "invoke --function-name <PollerFunctionName output of the stack>",
            "update-function-code --function-name <FunctionName output of the stack>",
            "wait function-updated --function-name <FunctionName output of the stack>",
        ]
        self.assertEqual(len(steps), len(wanted), result.stdout)
        for step, part in zip(steps, wanted):
            self.assertIn(part, step)
        self.assertIn(f"--cli-read-timeout 300 --query FunctionError --output text {self.build / 'first-build.json'}", steps[5])
        self.assertTrue(steps[8].endswith("(mode poller only)"))
        self.assertFalse(steps[5].endswith("(mode poller only)"))

    def test_a_deploy_uses_only_the_named_profile_in_sydney(self):
        result = self.run_deploy("personal", "--account", "111122223333")

        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.aws_calls()
        self.assertEqual(
            [" ".join(call.split()[4:6]) for call in calls],
            [
                "sts get-caller-identity",
                "cloudformation describe-stacks",
                "lambda get-account-settings",
                "cloudformation deploy",
                "cloudformation describe-stacks",  # the builder's name
                "lambda update-function-code",
                "lambda wait",
                "lambda invoke",  # the first build publishes the timetable
                "cloudformation describe-stacks",  # the poller's name
                "lambda update-function-code",
                "lambda wait",
                "lambda invoke",  # the first poll fills the table
                "cloudformation describe-stacks",  # the reader's name
                "lambda update-function-code",
                "lambda wait",
                "cloudformation describe-stacks",  # the URL
                "cloudformation describe-stacks",  # the manifest's address
            ],
        )
        # The timetable is published and the table filled before the reader changes.
        uploads = [call.split("--function-name ")[1].split()[0] for call in calls if " update-function-code " in call]
        self.assertEqual(uploads, ["torrens-realtime-builder", "torrens-realtime-poller", "torrens-realtime"])
        build, poll = [call for call in calls if " lambda invoke " in call]
        # A run by hand: the deploy does not wait out the schedule's half hour.
        self.assertIn('--function-name torrens-realtime-builder --payload {"force": true}', build)
        self.assertTrue(build.endswith(str(self.build / "first-build.json")))
        # A build outlasts the 60 s the CLI waits by default; 300 s is longer than the builder may run.
        self.assertIn("--cli-read-timeout 300 ", build)
        self.assertGreater(300, template()["Resources"]["BuilderFunction"]["Properties"]["Timeout"])
        self.assertIn("--function-name torrens-realtime-poller --payload {}", poll)
        self.assertTrue(poll.endswith(str(self.build / "first-poll.json")))
        self.assertNotIn("--cli-read-timeout", poll)
        for call in calls:
            self.assertTrue(call.startswith("--profile personal --region ap-southeast-2 "), call)
        # The fake saw none of the credentials or settings from the calling shell.
        seen = {line for line in self.log.read_text().splitlines() if line.startswith("env:")}
        self.assertEqual(seen, {"env:unset:unset:unset"})

        deploy = next(call for call in calls if " cloudformation deploy " in call)
        self.assertIn(f"--template-file {BACKEND / 'template.json'}", deploy)
        self.assertIn("--capabilities CAPABILITY_IAM", deploy)
        self.assertIn("--stack-name torrens-realtime ", deploy)
        self.assertIn("--parameter-overrides Mode=poller ReservedConcurrency=1 SystemLogLevel=WARN", deploy)
        self.assertNotIn("--s3-bucket", deploy)
        upload = [call for call in calls if " update-function-code " in call][-1]
        self.assertIn(f"--function-name torrens-realtime --zip-file fileb://{self.build / 'function.zip'}", upload)
        self.assertTrue((self.build / "function.zip").is_file())
        self.assertIn(
            "https://abc123.lambda-url.ap-southeast-2.on.aws/v1/predictions?feed=", result.stdout
        )
        self.assertIn('first build: {"build": "published", "published": 1735, "upstream": 1735}', result.stdout)
        self.assertIn("timetable: https://timetable.example/manifest.json", result.stdout)

    def test_stops_when_the_profile_is_another_account(self):
        result = self.run_deploy("personal", "--account", "999988887777")

        self.assertEqual(result.returncode, 1)
        self.assertIn("belongs to account 111122223333, not 999988887777", result.stderr)
        self.assertEqual([" ".join(call.split()[4:6]) for call in self.aws_calls()], ["sts get-caller-identity"])

    def test_stops_before_creating_a_stack_the_account_would_refuse(self):
        result = self.run_deploy("personal", FAKE_UNRESERVED="10")

        self.assertEqual(result.returncode, 1)
        self.assertIn("--reserved-concurrency -1", result.stderr)
        self.assertFalse(any(" cloudformation deploy " in call for call in self.aws_calls()))

    def test_no_limit_and_off_skip_the_quota_check(self):
        for value in ("-1", "0"):
            with self.subTest(reserved=value):
                self.log.unlink(missing_ok=True)
                result = self.run_deploy("personal", "--reserved-concurrency", value, FAKE_UNRESERVED="10")

                self.assertEqual(result.returncode, 0, result.stderr)
                calls = self.aws_calls()
                self.assertFalse(any("get-account-settings" in call for call in calls))
                self.assertTrue(any(f"ReservedConcurrency={value} " in call for call in calls))

    def test_an_existing_stack_is_updated_in_place(self):
        result = self.run_deploy("personal", "--reserved-concurrency", "-1", FAKE_STACK_STATUS="UPDATE_COMPLETE", FAKE_UNRESERVED="10")

        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.aws_calls()
        self.assertTrue(any("cloudformation deploy --stack-name torrens-realtime " in call and "ReservedConcurrency=-1 " in call for call in calls))
        self.assertFalse(any("delete-stack" in call or "create-stack" in call for call in calls))

    def test_an_update_the_account_would_refuse_is_stopped_too(self):
        result = self.run_deploy("personal", FAKE_STACK_STATUS="UPDATE_COMPLETE", FAKE_UNRESERVED="10")

        self.assertEqual(result.returncode, 1)
        self.assertIn("--reserved-concurrency -1", result.stderr)
        self.assertFalse(any(" cloudformation deploy " in call for call in self.aws_calls()))

    def test_the_reader_is_left_alone_when_the_first_poll_stores_nothing(self):
        failures = {
            "a feed could not be fetched": {"FAKE_POLL_RESULT": '{"trip_updates": "fetch failed", "service_alerts": "stored", "version": "stored"}'},
            "the table could not be written": {"FAKE_POLL_RESULT": '{"trip_updates": "store failed", "service_alerts": "store failed", "version": "store failed"}'},
            "the placeholder code answered": {"FAKE_POLL_RESULT": '{"skipped": "the function code has not been uploaded yet"}'},
            "the function failed": {"FAKE_POLL_RESULT": '{"errorMessage": "boom"}', "FAKE_POLL_ERROR": "Unhandled"},
        }
        for name, fake in failures.items():
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                result = self.run_deploy("personal", **fake)

                self.assertEqual(result.returncode, 1)
                self.assertIn("The reader was left as it was", result.stderr)
                uploads = [call.split("--function-name ")[1].split()[0] for call in self.aws_calls() if " update-function-code " in call]
                self.assertEqual(uploads, ["torrens-realtime-builder", "torrens-realtime-poller"])

    def test_a_first_build_that_leaves_a_timetable_published_lets_the_deploy_go_on(self):
        fine = {
            hosting.BUILD_PUBLISHED: '{"build": "published", "published": 1735, "upstream": 1735}',
            hosting.BUILD_NOTHING_NEW: '{"build": "nothing new", "published": 1735, "upstream": 1735}',
            # The schedule's own run got there first and is building. The timetable before it is still served.
            hosting.BUILD_BUSY: '{"build": "busy", "published": 1735, "upstream": 1736}',
            # A build was tried in the last half hour.
            hosting.BUILD_WAITING: '{"build": "waiting", "published": 1735, "upstream": 1736}',
            # The new feed failed the pipeline's checks, and the timetable before it is still served.
            hosting.BUILD_REFUSED: '{"build": "refused", "published": 1735, "upstream": 1736}',
        }
        for outcome, report in fine.items():
            with self.subTest(outcome):
                self.log.unlink(missing_ok=True)
                result = self.run_deploy("personal", FAKE_BUILD_RESULT=report)

                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"first build: {report}", result.stdout)
                self.assertEqual("the timetable of feed 1735 stays published" in result.stdout, outcome == hosting.BUILD_REFUSED)
                uploads = [call.split("--function-name ")[1].split()[0] for call in self.aws_calls() if " update-function-code " in call]
                self.assertEqual(uploads, ["torrens-realtime-builder", "torrens-realtime-poller", "torrens-realtime"])

    def test_the_poller_and_the_reader_are_left_alone_when_the_first_build_publishes_nothing(self):
        failures = {
            "the feed was refused and nothing is published": {"FAKE_BUILD_RESULT": '{"build": "refused", "published": null, "upstream": 1735}'},
            # Another build holds the lease, and it may yet fail: the bucket is empty for now.
            "a build is running and nothing is published": {"FAKE_BUILD_RESULT": '{"build": "busy", "published": null, "upstream": 1735}'},
            "waiting and nothing is published": {"FAKE_BUILD_RESULT": '{"build": "waiting", "published": null, "upstream": 1735}'},
            "the feed was refused and the report names no version": {"FAKE_BUILD_RESULT": '{"build": "refused"}'},
            "the feed was refused and the version is not a number": {"FAKE_BUILD_RESULT": '{"build": "refused", "published": true, "upstream": 1735}'},
            "a failed build with a timetable published": {"FAKE_BUILD_RESULT": '{"build": "failed: upload", "published": 1735, "upstream": 1736}'},
            "the build failed": {"FAKE_BUILD_RESULT": '{"build": "failed: upload", "published": null, "upstream": 1735}'},
            "the placeholder code answered": {"FAKE_BUILD_RESULT": '{"skipped": "the function code has not been uploaded yet"}'},
            "the function failed": {"FAKE_BUILD_RESULT": '{"errorMessage": "boom"}', "FAKE_BUILD_ERROR": "Unhandled"},
            "the function failed with a fine word in its answer": {"FAKE_BUILD_RESULT": '{"build": "published"}', "FAKE_BUILD_ERROR": "Unhandled"},
            "the answer is not a report": {"FAKE_BUILD_RESULT": '"published"'},
            "the answer is not JSON": {"FAKE_BUILD_RESULT": "Task timed out"},
        }
        for name, fake in failures.items():
            with self.subTest(name):
                self.log.unlink(missing_ok=True)
                result = self.run_deploy("personal", **fake)

                self.assertEqual(result.returncode, 1)
                self.assertIn("The code of the poller and the reader was left as it was", result.stderr)
                calls = self.aws_calls()
                uploads = [call.split("--function-name ")[1].split()[0] for call in calls if " update-function-code " in call]
                self.assertEqual(uploads, ["torrens-realtime-builder"])
                # Nothing after the build: no first poll either.
                self.assertIn(" lambda invoke --function-name torrens-realtime-builder ", calls[-1])

    def test_the_first_build_runs_in_every_mode(self):
        # The app needs its timetable even when real time is off.
        for mode in ("poller", "on-demand", "off"):
            with self.subTest(mode=mode):
                self.log.unlink(missing_ok=True)
                result = self.run_deploy("personal", "--mode", mode)

                self.assertEqual(result.returncode, 0, result.stderr)
                invoked = [call.split("--function-name ")[1].split()[0] for call in self.aws_calls() if " lambda invoke " in call]
                self.assertEqual(invoked[0], "torrens-realtime-builder")

    def test_on_demand_and_off_make_no_first_poll(self):
        for mode in ("on-demand", "off"):
            with self.subTest(mode=mode):
                self.log.unlink(missing_ok=True)
                result = self.run_deploy("personal", "--mode", mode)

                self.assertEqual(result.returncode, 0, result.stderr)
                calls = self.aws_calls()
                self.assertFalse(any(" lambda invoke " in call and "poller" in call for call in calls))
                self.assertTrue(any(f"--parameter-overrides Mode={mode} " in call for call in calls))
                self.assertIn(f"deployed in mode {mode}", result.stdout)

    def test_refuses_an_unknown_mode(self):
        result = self.run_deploy("personal", "--mode", "stored")

        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.aws_calls(), [])

    def test_says_how_to_clear_a_stack_left_by_a_failed_first_deploy(self):
        result = self.run_deploy("personal", FAKE_STACK_STATUS="ROLLBACK_COMPLETE")

        self.assertEqual(result.returncode, 1)
        self.assertIn("cloudformation delete-stack --stack-name torrens-realtime", result.stderr)
        self.assertFalse(any(" cloudformation deploy " in call for call in self.aws_calls()))


if __name__ == "__main__":
    unittest.main()
