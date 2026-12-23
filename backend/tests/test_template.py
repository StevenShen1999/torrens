"""Checks of the deploy template that need no AWS: it parses, its references
resolve, and it carries the settings the design depends on."""

import json
import pathlib
import unittest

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

    def test_the_role_can_only_write_to_its_own_log_group(self):
        role = self.resources["Role"]["Properties"]
        statements = [s for policy in role["Policies"] for s in policy["PolicyDocument"]["Statement"]]

        self.assertNotIn("ManagedPolicyArns", role)
        self.assertEqual(len(statements), 1)
        self.assertEqual(statements[0]["Action"], ["logs:CreateLogStream", "logs:PutLogEvents"])
        self.assertEqual(statements[0]["Resource"], {"Fn::GetAtt": ["LogGroup", "Arn"]})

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
                "AWS::IAM::Role",
                "AWS::Lambda::Function",
                "AWS::Lambda::Permission",
                "AWS::Lambda::Permission",
                "AWS::Lambda::Url",
                "AWS::Logs::LogGroup",
            ],
        )


if __name__ == "__main__":
    unittest.main()
