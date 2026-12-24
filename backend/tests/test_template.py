"""Checks of the deploy template that need no AWS: it parses, its references
resolve, and it carries the settings the design depends on."""

import json
import pathlib
import re
import unittest

import index
from torrens_realtime import hosting
from torrens_realtime.stored import VEHICLES_KEY, VEHICLES_LEASE_KEY

BACKEND = pathlib.Path(__file__).resolve().parent.parent
TEMPLATE_PATH = BACKEND / "template.json"
PSEUDO = {"AWS::NoValue", "AWS::Region", "AWS::AccountId", "AWS::StackName", "AWS::Partition"}
MANIFEST_URL = {"Fn::Sub": "https://${Distribution.DomainName}/" + hosting.MANIFEST_KEY}
# AWS's managed cache policy "CachingOptimizedForUncompressedObjects": the origin's
# Cache-Control decides, between 1 s and a year; nothing but the path is in the cache key.
CACHE_AS_THE_OBJECT_SAYS = "b2884449-e4de-46a7-ac36-70bc7f1ddd6d"


def walk(node):
    yield node
    children = node.values() if isinstance(node, dict) else node if isinstance(node, list) else ()
    for child in children:
        yield from walk(child)


class TemplateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.template = json.loads(TEMPLATE_PATH.read_text(encoding="utf-8"))
        cls.resources = cls.template["Resources"]
        cls.function = cls.resources["Function"]["Properties"]

    def test_is_small_enough_to_deploy_without_a_bucket(self):
        # `aws cloudformation deploy` needs an S3 bucket above 51,200 bytes.
        self.assertLess(TEMPLATE_PATH.stat().st_size, 51_200)

    def test_every_reference_points_at_something_defined(self):
        names = set(self.template["Parameters"]) | set(self.resources) | PSEUDO
        for node in walk(self.template):
            if isinstance(node, dict) and "Ref" in node:
                self.assertIn(node["Ref"], names)
            if isinstance(node, dict) and "Fn::GetAtt" in node:
                self.assertIn(node["Fn::GetAtt"][0], self.resources)
            if isinstance(node, dict) and "Fn::If" in node:
                self.assertIn(node["Fn::If"][0], self.template["Conditions"])
            if isinstance(node, dict) and "Fn::Sub" in node:
                self.assertIsInstance(node["Fn::Sub"], str)  # the one-argument form: every name is the template's
                for name in re.findall(r"\$\{([^}]+)\}", node["Fn::Sub"]):
                    resource, dot, _ = name.partition(".")
                    self.assertIn(resource, set(self.resources) if dot else names, name)

    def test_nothing_in_the_template_names_an_account_or_a_place_on_the_internet(self):
        text = TEMPLATE_PATH.read_text(encoding="utf-8")

        self.assertIsNone(re.search(r"\b\d{12}\b", text))  # an account id
        self.assertNotIn("cloudfront.net", text)
        self.assertNotIn("lambda-url", text)
        self.assertNotIn("BucketName", [key for r in self.resources.values() for key in r.get("Properties", {})])

    def test_function_settings(self):
        self.assertEqual(self.function["Runtime"], "python3.14")
        self.assertEqual(self.function["Architectures"], ["arm64"])
        self.assertEqual(self.function["MemorySize"], 512)
        self.assertNotIn("VpcConfig", self.function)
        self.assertNotIn("Layers", self.function)

    def test_the_handler_exists_in_the_code_that_gets_uploaded(self):
        module, name = self.function["Handler"].split(".")

        self.assertTrue((BACKEND / f"{module}.py").is_file())
        self.assertIn(f"\n{name} = ", (BACKEND / f"{module}.py").read_text(encoding="utf-8"))

    def test_the_placeholder_code_runs_and_says_it_is_a_placeholder(self):
        scope: dict = {}
        exec(compile(self.function["Code"]["ZipFile"], "index.py", "exec"), scope)

        result = scope["handler"]({}, None)

        self.assertEqual(result["statusCode"], 503)
        self.assertEqual(result["headers"]["Cache-Control"], "no-store")
        self.assertEqual(list(json.loads(result["body"])), ["error"])

    def test_the_flood_guard_is_a_parameter_that_can_be_zero_or_left_out(self):
        parameter = self.template["Parameters"]["ReservedConcurrency"]

        self.assertEqual(parameter["Type"], "Number")
        self.assertLessEqual(parameter["MinValue"], 0)
        self.assertEqual(parameter["Default"], 1)  # one person's phone
        self.assertEqual(
            self.function["ReservedConcurrentExecutions"],
            {"Fn::If": ["HasReservedConcurrency", {"Ref": "ReservedConcurrency"}, {"Ref": "AWS::NoValue"}]},
        )
        self.assertEqual(
            self.template["Conditions"]["HasReservedConcurrency"],
            {"Fn::Not": [{"Fn::Equals": [{"Ref": "ReservedConcurrency"}, -1]}]},
        )

    def test_logs_are_kept_14_days_in_the_group_the_function_writes_to(self):
        group = self.resources["LogGroup"]["Properties"]

        self.assertEqual(group["RetentionInDays"], 14)
        self.assertEqual(self.function["LoggingConfig"]["LogGroup"], {"Ref": "LogGroup"})
        # Level filtering, which drops Lambda's own START and REPORT lines, needs JSON.
        self.assertEqual(self.function["LoggingConfig"]["LogFormat"], "JSON")
        self.assertEqual(self.template["Parameters"]["SystemLogLevel"]["Default"], "WARN")

    def statements(self, role: str) -> list[dict]:
        properties = self.resources[role]["Properties"]
        self.assertNotIn("ManagedPolicyArns", properties)
        return [s for policy in properties["Policies"] for s in policy["PolicyDocument"]["Statement"]]

    def test_the_reader_may_read_the_table_write_positions_and_its_own_log_and_nothing_else(self):
        table = {"Fn::GetAtt": ["Table", "Arn"]}

        self.assertEqual(
            self.statements("Role"),
            [
                {
                    "Effect": "Allow",
                    "Action": ["logs:CreateLogStream", "logs:PutLogEvents"],
                    "Resource": {"Fn::GetAtt": ["LogGroup", "Arn"]},
                },
                {"Effect": "Allow", "Action": ["dynamodb:GetItem", "dynamodb:BatchGetItem"], "Resource": table},
                {
                    "Effect": "Allow",
                    "Action": "dynamodb:PutItem",
                    "Resource": table,
                    # Only the two items the positions lease needs.
                    "Condition": {"ForAllValues:StringEquals": {"dynamodb:LeadingKeys": [VEHICLES_KEY, VEHICLES_LEASE_KEY]}},
                },
                # The history: read only, and only by query.
                {"Effect": "Allow", "Action": "dynamodb:Query", "Resource": {"Fn::GetAtt": ["HistoryTable", "Arn"]}},
            ],
        )

    def test_the_poller_may_write_the_table_and_its_own_log_and_nothing_else(self):
        self.assertEqual(
            self.statements("PollerRole"),
            [
                {
                    "Effect": "Allow",
                    "Action": ["logs:CreateLogStream", "logs:PutLogEvents"],
                    "Resource": {"Fn::GetAtt": ["PollerLogGroup", "Arn"]},
                },
                {
                    "Effect": "Allow",
                    "Action": ["dynamodb:PutItem", "dynamodb:BatchWriteItem"],
                    "Resource": {"Fn::GetAtt": ["Table", "Arn"]},
                },
                # A new copy of the poller reads what the last one left: its state and its last poll.
                {
                    "Effect": "Allow",
                    "Action": ["dynamodb:GetItem", "dynamodb:BatchGetItem"],
                    "Resource": {"Fn::GetAtt": ["Table", "Arn"]},
                },
                # The history: write a trip, and read one back to merge a trip that reappeared.
                {
                    "Effect": "Allow",
                    "Action": ["dynamodb:PutItem", "dynamodb:GetItem"],
                    "Resource": {"Fn::GetAtt": ["HistoryTable", "Arn"]},
                },
            ],
        )

    def test_the_reader_cannot_write_the_history(self):
        on_history = [s for s in self.statements("Role") if s["Resource"] == {"Fn::GetAtt": ["HistoryTable", "Arn"]}]

        self.assertEqual([s["Action"] for s in on_history], ["dynamodb:Query"])

    def test_the_history_table(self):
        table = self.resources["HistoryTable"]["Properties"]

        self.assertEqual(table["BillingMode"], "PROVISIONED")
        # One trip, the last N days: one query on this key, newest day first.
        self.assertEqual(
            table["KeySchema"], [{"AttributeName": "trip", "KeyType": "HASH"}, {"AttributeName": "day", "KeyType": "RANGE"}]
        )
        self.assertEqual(
            table["AttributeDefinitions"],
            [{"AttributeName": "trip", "AttributeType": "S"}, {"AttributeName": "day", "AttributeType": "N"}],
        )
        self.assertEqual(table["TimeToLiveSpecification"], {"AttributeName": "expires", "Enabled": True})
        self.assertEqual(
            table["ProvisionedThroughput"],
            {"ReadCapacityUnits": {"Ref": "HistoryReadUnits"}, "WriteCapacityUnits": {"Ref": "HistoryWriteUnits"}},
        )
        for extra in ("GlobalSecondaryIndexes", "LocalSecondaryIndexes", "StreamSpecification"):
            self.assertNotIn(extra, table)
        # A year of records outlives a deleted stack.
        self.assertEqual(self.resources["HistoryTable"]["DeletionPolicy"], "Retain")

    def test_both_tables_together_stay_inside_the_free_25_and_25(self):
        parameters = self.template["Parameters"]
        reads = parameters["TableReadUnits"]["Default"] + parameters["HistoryReadUnits"]["Default"]
        writes = parameters["TableWriteUnits"]["Default"] + parameters["HistoryWriteUnits"]["Default"]

        self.assertEqual((reads, writes), (20, 15))
        self.assertLessEqual(reads, 25)
        self.assertLessEqual(writes, 25)
        # And no choice of the parameters can leave it.
        self.assertLessEqual(parameters["TableReadUnits"]["Default"] + parameters["HistoryReadUnits"]["MaxValue"], 25)
        self.assertLessEqual(parameters["TableWriteUnits"]["Default"] + parameters["HistoryWriteUnits"]["MaxValue"], 25)

    def test_the_reader_and_the_poller_are_told_the_history_table(self):
        for function in ("Function", "PollerFunction"):
            variables = self.resources[function]["Properties"]["Environment"]["Variables"]
            self.assertEqual(variables["TORRENS_HISTORY_TABLE"], {"Ref": "HistoryTable"})

    def test_the_schedules_may_start_the_poller_and_the_builder_and_nothing_else(self):
        role = self.resources["SchedulerRole"]["Properties"]

        self.assertEqual(
            self.statements("SchedulerRole"),
            [
                {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": {"Fn::GetAtt": ["PollerFunction", "Arn"]}},
                {"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": {"Fn::GetAtt": ["BuilderFunction", "Arn"]}},
            ],
        )
        (trust,) = role["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(trust["Principal"], {"Service": "scheduler.amazonaws.com"})
        self.assertEqual(trust["Condition"], {"StringEquals": {"aws:SourceAccount": {"Ref": "AWS::AccountId"}}})

    def test_no_statement_uses_a_wildcard(self):
        roles = [name for name, resource in self.resources.items() if resource["Type"] == "AWS::IAM::Role"]
        self.assertEqual(roles, ["Role", "PollerRole", "SchedulerRole", "BuilderRole"])
        for role in roles:
            for statement in self.statements(role):
                with self.subTest(role=role, action=statement["Action"]):
                    actions = statement["Action"] if isinstance(statement["Action"], list) else [statement["Action"]]
                    self.assertFalse(any("*" in action for action in actions))
                    self.assertNotEqual(statement["Resource"], "*")

    def test_the_reader_and_its_url_keep_their_names_so_the_address_does_not_change(self):
        # A stack update replaces a resource whose logical id or name changes,
        # and a replaced function URL gets a new address.
        self.assertEqual(self.function["FunctionName"], {"Ref": "FunctionName"})
        self.assertEqual(self.template["Parameters"]["FunctionName"]["Default"], "torrens-realtime")
        self.assertEqual(self.function["Handler"], "index.handler")
        self.assertEqual(
            self.resources["Url"],
            {
                "Type": "AWS::Lambda::Url",
                "Properties": {"TargetFunctionArn": {"Fn::GetAtt": ["Function", "Arn"]}, "AuthType": "NONE"},
            },
        )
        self.assertEqual(
            self.resources["UrlPermission"]["Properties"],
            {"FunctionName": {"Ref": "Function"}, "Action": "lambda:InvokeFunctionUrl", "Principal": "*", "FunctionUrlAuthType": "NONE"},
        )
        self.assertEqual(
            self.resources["UrlInvokePermission"]["Properties"],
            {"FunctionName": {"Ref": "Function"}, "Action": "lambda:InvokeFunction", "Principal": "*", "InvokedViaFunctionUrl": True},
        )
        self.assertEqual(self.resources["LogGroup"]["Properties"]["LogGroupName"], {"Fn::Sub": "/aws/lambda/${FunctionName}"})
        self.assertEqual(self.resources["Role"]["Type"], "AWS::IAM::Role")
        self.assertEqual(self.template["Outputs"]["FunctionUrl"]["Value"], {"Fn::GetAtt": ["Url", "FunctionUrl"]})

    def test_the_reader_is_told_its_mode_and_its_table(self):
        self.assertEqual(
            self.function["Environment"],
            {"Variables": {"TORRENS_MODE": {"Ref": "Mode"}, "TORRENS_TABLE": {"Ref": "Table"}, "TORRENS_HISTORY_TABLE": {"Ref": "HistoryTable"}}},
        )
        mode = self.template["Parameters"]["Mode"]
        self.assertEqual(mode["Default"], "poller")
        self.assertEqual(tuple(mode["AllowedValues"]), index.MODES)

    def test_the_table_is_provisioned_inside_the_free_allowance(self):
        table = self.resources["Table"]["Properties"]

        self.assertEqual(table["BillingMode"], "PROVISIONED")  # on-demand has no free allowance
        self.assertEqual(
            table["ProvisionedThroughput"],
            {"ReadCapacityUnits": {"Ref": "TableReadUnits"}, "WriteCapacityUnits": {"Ref": "TableWriteUnits"}},
        )
        for name in ("TableReadUnits", "TableWriteUnits"):
            parameter = self.template["Parameters"][name]
            self.assertEqual(parameter["Default"], 10)
            self.assertLessEqual(parameter["MaxValue"], 25)  # the always-free 25 a second
        self.assertEqual(table["KeySchema"], [{"AttributeName": "feed", "KeyType": "HASH"}])
        self.assertEqual(table["AttributeDefinitions"], [{"AttributeName": "feed", "AttributeType": "S"}])
        for extra in ("GlobalSecondaryIndexes", "StreamSpecification", "PointInTimeRecoverySpecification", "SSESpecification"):
            self.assertNotIn(extra, table)

    def test_the_poller_function(self):
        poller = self.resources["PollerFunction"]["Properties"]

        self.assertEqual((poller["Runtime"], poller["Architectures"], poller["MemorySize"]), ("python3.14", ["arm64"], 512))
        self.assertEqual(poller["Handler"], "index.poll")
        self.assertTrue(callable(index.poll))
        self.assertEqual(
            poller["Environment"],
            {
                "Variables": {
                    "TORRENS_TABLE": {"Ref": "Table"},
                    "TORRENS_HISTORY_TABLE": {"Ref": "HistoryTable"},
                    # Where the recorder reads the published timetable: the distribution, never a name written here.
                    hosting.ENV_MANIFEST_URL: MANIFEST_URL,
                }
            },
        )
        self.assertEqual(hosting.ENV_MANIFEST_URL, "TORRENS_MANIFEST_URL")
        self.assertLess(poller["Timeout"], 60)  # a run must end before the next one starts
        self.assertEqual(poller["Role"], {"Fn::GetAtt": ["PollerRole", "Arn"]})
        self.assertEqual(poller["LoggingConfig"]["LogGroup"], {"Ref": "PollerLogGroup"})
        self.assertEqual(self.resources["PollerLogGroup"]["Properties"]["RetentionInDays"], 14)
        self.assertNotIn("VpcConfig", poller)
        self.assertNotIn("ReservedConcurrentExecutions", poller)
        self.assertGreaterEqual(poller["Timeout"], 30)

    def test_the_pollers_placeholder_code_runs_and_stores_nothing(self):
        scope: dict = {}
        exec(compile(self.resources["PollerFunction"]["Properties"]["Code"]["ZipFile"], "index.py", "exec"), scope)

        self.assertEqual(list(scope["poll"]({}, None)), ["skipped"])

    def test_the_schedule_runs_the_poller_every_minute_while_the_mode_is_poller(self):
        schedule = self.resources["Schedule"]["Properties"]

        self.assertEqual(schedule["ScheduleExpression"], "cron(* * * * ? *)")
        self.assertEqual(schedule["FlexibleTimeWindow"], {"Mode": "OFF"})
        self.assertEqual(schedule["State"], {"Fn::If": ["Polling", "ENABLED", "DISABLED"]})
        self.assertEqual(self.template["Conditions"]["Polling"], {"Fn::Equals": [{"Ref": "Mode"}, "poller"]})
        target = schedule["Target"]
        self.assertEqual(target["Arn"], {"Fn::GetAtt": ["PollerFunction", "Arn"]})
        self.assertEqual(target["RoleArn"], {"Fn::GetAtt": ["SchedulerRole", "Arn"]})
        self.assertEqual(target["RetryPolicy"]["MaximumRetryAttempts"], 0)  # the next minute is the retry
        # The poller reads the minute it was meant for from this.
        self.assertEqual(index.scheduled_minute(json.loads(target["Input"].replace("<aws.scheduler.scheduled-time>", "2027-01-15T08:05:00Z"))), 30000005)

    def test_the_url_is_public_and_has_both_permissions_it_needs(self):
        self.assertEqual(self.resources["Url"]["Properties"]["AuthType"], "NONE")
        permissions = [r["Properties"] for r in self.resources.values() if r["Type"] == "AWS::Lambda::Permission"]
        by_action = {p["Action"]: p for p in permissions}

        self.assertEqual(set(by_action), {"lambda:InvokeFunctionUrl", "lambda:InvokeFunction"})
        self.assertEqual(by_action["lambda:InvokeFunctionUrl"]["FunctionUrlAuthType"], "NONE")
        # Without this the function could be invoked directly, not only through the URL.
        self.assertIs(by_action["lambda:InvokeFunction"]["InvokedViaFunctionUrl"], True)

    def test_only_free_resource_types_are_used(self):
        # Free to have. What is used is charged past each service's free
        # allowance; of these only the bucket's is not for good (S3's lasts a
        # year), and a year of bundles is a few hundred megabytes.
        types = sorted(resource["Type"] for resource in self.resources.values())

        self.assertEqual(
            types,
            [
                "AWS::CloudFront::Distribution",
                "AWS::CloudFront::OriginAccessControl",
                "AWS::DynamoDB::Table",
                "AWS::DynamoDB::Table",
                "AWS::IAM::Role",
                "AWS::IAM::Role",
                "AWS::IAM::Role",
                "AWS::IAM::Role",
                "AWS::Lambda::EventInvokeConfig",
                "AWS::Lambda::Function",
                "AWS::Lambda::Function",
                "AWS::Lambda::Function",
                "AWS::Lambda::Permission",
                "AWS::Lambda::Permission",
                "AWS::Lambda::Url",
                "AWS::Logs::LogGroup",
                "AWS::Logs::LogGroup",
                "AWS::Logs::LogGroup",
                "AWS::S3::Bucket",
                "AWS::S3::BucketPolicy",
                "AWS::Scheduler::Schedule",
                "AWS::Scheduler::Schedule",
            ],
        )

    # The timetable: a private bucket, a distribution in front of it, and the builder that fills it.

    def test_the_bucket_is_private_named_by_cloudformation_and_outlives_the_stack(self):
        bucket = self.resources["Bucket"]

        self.assertEqual(
            bucket["Properties"],
            {
                "PublicAccessBlockConfiguration": {
                    "BlockPublicAcls": True,
                    "BlockPublicPolicy": True,
                    "IgnorePublicAcls": True,
                    "RestrictPublicBuckets": True,
                }
            },
        )
        # Old bundles are kept, whatever happens to the stack.
        # Kept when the stack is deleted or the bucket replaced, but not when
        # the deploy that first makes it rolls back: that would leave an empty bucket behind.
        self.assertEqual((bucket["DeletionPolicy"], bucket["UpdateReplacePolicy"]), ("RetainExceptOnCreate", "Retain"))

    def test_only_the_distribution_may_read_the_bucket_and_it_may_do_nothing_else(self):
        policy = self.resources["BucketPolicy"]["Properties"]

        self.assertEqual(policy["Bucket"], {"Ref": "Bucket"})
        self.assertEqual(
            policy["PolicyDocument"]["Statement"],
            [
                {
                    "Effect": "Allow",
                    "Principal": {"Service": "cloudfront.amazonaws.com"},
                    "Action": "s3:GetObject",
                    "Resource": {"Fn::Sub": "${Bucket.Arn}/*"},
                    # Any distribution of any account is this principal; the condition names ours.
                    "Condition": {
                        "StringEquals": {
                            "AWS:SourceArn": {"Fn::Sub": "arn:${AWS::Partition}:cloudfront::${AWS::AccountId}:distribution/${Distribution}"}
                        }
                    },
                }
            ],
        )
        self.assertEqual([r for r in self.resources.values() if r["Type"] == "AWS::S3::BucketPolicy"], [self.resources["BucketPolicy"]])

    def test_the_distribution_signs_its_requests_to_the_bucket(self):
        control = self.resources["OriginAccessControl"]["Properties"]["OriginAccessControlConfig"]
        (origin,) = self.resources["Distribution"]["Properties"]["DistributionConfig"]["Origins"]

        self.assertEqual((control["OriginAccessControlOriginType"], control["SigningBehavior"], control["SigningProtocol"]), ("s3", "always", "sigv4"))
        # At most 64 characters, even with the longest name that leaves room for "-builder" in a function's 64.
        self.assertLessEqual(len(control["Name"]["Fn::Sub"].replace("${FunctionName}", "x" * 56)), 64)
        self.assertEqual(
            origin,
            {
                "Id": "bucket",
                # The bucket's own address in its region, not a website endpoint: only that takes signed requests.
                "DomainName": {"Fn::GetAtt": ["Bucket", "RegionalDomainName"]},
                "OriginAccessControlId": {"Fn::GetAtt": ["OriginAccessControl", "Id"]},
                # CloudFormation wants this present and empty when an access control is used.
                "S3OriginConfig": {"OriginAccessIdentity": ""},
            },
        )

    def test_the_distribution_serves_https_reads_and_caches_as_each_object_says(self):
        config = self.resources["Distribution"]["Properties"]["DistributionConfig"]

        self.assertIs(config["Enabled"], True)
        self.assertEqual(
            config["DefaultCacheBehavior"],
            {
                "TargetOriginId": "bucket",
                "ViewerProtocolPolicy": "https-only",  # plain HTTP is refused, not redirected
                "AllowedMethods": ["GET", "HEAD"],
                # The builder sets Cache-Control on each object: a minute for the manifest, a year for a bundle.
                "CachePolicyId": CACHE_AS_THE_OBJECT_SAYS,
                # A bundle is checked against the manifest's hash: every file goes out as it was stored.
                "Compress": False,
            },
        )
        # The app's users are in Adelaide. Only this price class has edge locations in Australia.
        self.assertEqual(config["PriceClass"], "PriceClass_All")
        for extra in ("Logging", "WebACLId", "Aliases", "ViewerCertificate", "CacheBehaviors", "CustomErrorResponses", "DefaultRootObject"):
            self.assertNotIn(extra, config)

    def test_the_builder_function(self):
        builder = self.resources["BuilderFunction"]["Properties"]

        self.assertEqual((builder["Runtime"], builder["Architectures"], builder["MemorySize"], builder["Timeout"]), ("python3.14", ["arm64"], 2048, 240))
        self.assertEqual(builder["Handler"], "index.build")
        self.assertTrue(callable(index.build))
        self.assertEqual(builder["FunctionName"], {"Fn::Sub": "${FunctionName}-builder"})
        self.assertEqual(
            builder["Environment"],
            {"Variables": {hosting.ENV_BUCKET: {"Ref": "Bucket"}, hosting.ENV_TABLE: {"Ref": "Table"}}},
        )
        self.assertEqual((hosting.ENV_BUCKET, hosting.ENV_TABLE), ("TORRENS_BUCKET", "TORRENS_TABLE"))
        self.assertEqual(builder["Role"], {"Fn::GetAtt": ["BuilderRole", "Arn"]})
        self.assertEqual(builder["LoggingConfig"]["LogGroup"], {"Ref": "BuilderLogGroup"})
        self.assertEqual(builder["LoggingConfig"]["LogFormat"], "JSON")
        group = self.resources["BuilderLogGroup"]["Properties"]
        self.assertEqual(group, {"LogGroupName": {"Fn::Sub": "/aws/lambda/${FunctionName}-builder"}, "RetentionInDays": 14})
        # The account cannot reserve a copy for the builder: it holds a lease instead.
        self.assertNotIn("ReservedConcurrentExecutions", builder)
        for extra in ("VpcConfig", "Layers", "EphemeralStorage"):
            self.assertNotIn(extra, builder)
        # A build ends, and its lease runs out, before the schedule comes round again.
        self.assertLess(builder["Timeout"], hosting.BUILD_LEASE_SECONDS)
        self.assertLess(hosting.BUILD_LEASE_SECONDS, 300)

    def test_the_builders_placeholder_code_runs_and_builds_nothing(self):
        scope: dict = {}
        exec(compile(self.resources["BuilderFunction"]["Properties"]["Code"]["ZipFile"], "index.py", "exec"), scope)

        report = scope["build"]({}, None)

        self.assertEqual(list(report), ["skipped"])
        self.assertNotIn("build", report)  # so deploy.sh never takes it for a build

    def test_the_builder_may_write_its_log_fill_the_bucket_and_hold_its_lease_and_nothing_else(self):
        self.assertEqual(
            self.statements("BuilderRole"),
            [
                {
                    "Effect": "Allow",
                    "Action": ["logs:CreateLogStream", "logs:PutLogEvents"],
                    "Resource": {"Fn::GetAtt": ["BuilderLogGroup", "Arn"]},
                },
                # Read the published manifest, write a bundle and then the manifest. No delete: old bundles stay.
                {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject"], "Resource": {"Fn::Sub": "${Bucket.Arn}/*"}},
                # Without this, reading a manifest that is not there yet is answered "access denied", not "not found".
                {"Effect": "Allow", "Action": "s3:ListBucket", "Resource": {"Fn::GetAtt": ["Bucket", "Arn"]}},
                # Its two leases in the feed table (Store.take_lease), and no other item of it:
                # the one a build holds, and the one that spaces out tries after a build.
                {
                    "Effect": "Allow",
                    "Action": "dynamodb:PutItem",
                    "Resource": {"Fn::GetAtt": ["Table", "Arn"]},
                    "Condition": {"ForAllValues:StringEquals": {"dynamodb:LeadingKeys": [hosting.BUILD_LEASE_KEY, hosting.BUILD_RETRY_KEY]}},
                },
            ],
        )
        (trust,) = self.resources["BuilderRole"]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(trust["Principal"], {"Service": "lambda.amazonaws.com"})

    def test_only_the_builder_may_write_the_bucket(self):
        for role in ("Role", "PollerRole", "SchedulerRole"):
            for statement in self.statements(role):
                actions = statement["Action"] if isinstance(statement["Action"], list) else [statement["Action"]]
                self.assertFalse(any(action.startswith("s3:") for action in actions), role)

    def test_the_schedule_runs_the_builder_every_five_minutes_in_every_mode(self):
        schedule = self.resources["BuilderSchedule"]["Properties"]

        self.assertEqual(schedule["ScheduleExpression"], "rate(5 minutes)")
        self.assertEqual(schedule["FlexibleTimeWindow"], {"Mode": "OFF"})
        # The app needs its timetable whatever the real-time mode is.
        self.assertEqual(schedule["State"], "ENABLED")
        self.assertNotEqual(schedule["Name"], self.resources["Schedule"]["Properties"]["Name"])
        target = schedule["Target"]
        self.assertEqual(target["Arn"], {"Fn::GetAtt": ["BuilderFunction", "Arn"]})
        self.assertEqual(target["RoleArn"], {"Fn::GetAtt": ["SchedulerRole", "Arn"]})
        self.assertEqual(json.loads(target["Input"]), {})  # the event builder.py expects from the schedule
        self.assertEqual(target["RetryPolicy"], {"MaximumRetryAttempts": 0, "MaximumEventAgeInSeconds": 60})

    def test_a_build_that_fails_is_not_run_again_before_the_next_one_is_due(self):
        # The schedule starts the function asynchronously, and Lambda by itself
        # runs a failed asynchronous call twice more. The next run is the retry.
        retries = self.resources["BuilderRetries"]

        self.assertEqual(retries["Type"], "AWS::Lambda::EventInvokeConfig")
        self.assertEqual(
            retries["Properties"],
            {"FunctionName": {"Ref": "BuilderFunction"}, "Qualifier": "$LATEST", "MaximumRetryAttempts": 0, "MaximumEventAgeInSeconds": 60},
        )

    def test_the_outputs_deploy_sh_and_the_owner_read(self):
        outputs = {name: output["Value"] for name, output in self.template["Outputs"].items()}

        self.assertEqual(
            outputs,
            {
                "FunctionName": {"Ref": "Function"},
                "FunctionUrl": {"Fn::GetAtt": ["Url", "FunctionUrl"]},
                "PollerFunctionName": {"Ref": "PollerFunction"},
                "TableName": {"Ref": "Table"},
                "HistoryTableName": {"Ref": "HistoryTable"},
                "BuilderFunctionName": {"Ref": "BuilderFunction"},
                "BucketName": {"Ref": "Bucket"},
                # The address the app is given. It exists only as a stack output.
                "ManifestUrl": MANIFEST_URL,
            },
        )


if __name__ == "__main__":
    unittest.main()
