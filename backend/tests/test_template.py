"""Checks of the deploy template that need no AWS: it parses, its references
resolve, and it carries the settings the design depends on."""

import json
import pathlib
import unittest

import index
from torrens_realtime.stored import VEHICLES_KEY, VEHICLES_LEASE_KEY

BACKEND = pathlib.Path(__file__).resolve().parent.parent
TEMPLATE_PATH = BACKEND / "template.json"
PSEUDO = {"AWS::NoValue", "AWS::Region", "AWS::AccountId", "AWS::StackName", "AWS::Partition"}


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
                # The token that starts the timetable workflow: that one parameter, read only.
                {
                    "Effect": "Allow",
                    "Action": "ssm:GetParameter",
                    "Resource": {
                        "Fn::Sub": "arn:${AWS::Partition}:ssm:${AWS::Region}:${AWS::AccountId}:parameter/${FunctionName}/github-workflow-token"
                    },
                },
            ],
        )

    def test_the_reader_cannot_read_the_workflow_token(self):
        self.assertFalse([s for s in self.statements("Role") if "ssm" in json.dumps(s)])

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

    def test_both_functions_are_told_the_history_table(self):
        for function in ("Function", "PollerFunction"):
            variables = self.resources[function]["Properties"]["Environment"]["Variables"]
            self.assertEqual(variables["TORRENS_HISTORY_TABLE"], {"Ref": "HistoryTable"})

    def test_the_schedule_may_start_the_poller_and_nothing_else(self):
        role = self.resources["SchedulerRole"]["Properties"]

        self.assertEqual(
            self.statements("SchedulerRole"),
            [{"Effect": "Allow", "Action": "lambda:InvokeFunction", "Resource": {"Fn::GetAtt": ["PollerFunction", "Arn"]}}],
        )
        (trust,) = role["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(trust["Principal"], {"Service": "scheduler.amazonaws.com"})
        self.assertEqual(trust["Condition"], {"StringEquals": {"aws:SourceAccount": {"Ref": "AWS::AccountId"}}})

    def test_no_statement_uses_a_wildcard(self):
        for role in ("Role", "PollerRole", "SchedulerRole"):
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
                    "TORRENS_WORKFLOW_TOKEN_PARAMETER": {"Fn::Sub": "/${FunctionName}/github-workflow-token"},
                }
            },
        )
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
        types = sorted(resource["Type"] for resource in self.resources.values())

        self.assertEqual(
            types,
            [
                "AWS::DynamoDB::Table",
                "AWS::DynamoDB::Table",
                "AWS::IAM::Role",
                "AWS::IAM::Role",
                "AWS::IAM::Role",
                "AWS::Lambda::Function",
                "AWS::Lambda::Function",
                "AWS::Lambda::Permission",
                "AWS::Lambda::Permission",
                "AWS::Lambda::Url",
                "AWS::Logs::LogGroup",
                "AWS::Logs::LogGroup",
                "AWS::Scheduler::Schedule",
            ],
        )


if __name__ == "__main__":
    unittest.main()
