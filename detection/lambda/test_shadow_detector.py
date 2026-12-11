import os
import sys
import types
import unittest

os.environ["ALLOWED_ROLE_NAMES"] = "iod-terraform-pipeline,iod-break-glass"
sys.modules.setdefault("boto3", types.ModuleType("boto3"))  # not needed for evaluate()
sys.path.insert(0, os.path.dirname(__file__))

import shadow_detector as sd  # noqa: E402


def assumed(role, agent="aws-sdk-go", console=None):
    d = {
        "eventName": "CreateBucket",
        "eventSource": "s3.amazonaws.com",
        "eventID": "e1",
        "awsRegion": "eu-west-1",
        "readOnly": False,
        "userAgent": agent,
        "recipientAccountId": "111122223333",
        "userIdentity": {
            "type": "AssumedRole",
            "arn": f"arn:aws:sts::111122223333:assumed-role/{role}/session",
            "sessionContext": {"sessionIssuer": {"type": "Role", "userName": role, "arn": f"arn:aws:iam::111122223333:role/{role}"}},
        },
    }
    if console:
        d["sessionCredentialFromConsole"] = "true"
    return d


class FakeClient:
    def __init__(self):
        self.calls = []

    def publish(self, **kw):
        self.calls.append(("publish", kw))

    def batch_import_findings(self, **kw):
        self.calls.append(("batch_import_findings", kw))


class FakeContext:
    invoked_function_arn = "arn:aws:lambda:eu-west-1:999999999999:function:iod-shadow-detector"


class DetectorTest(unittest.TestCase):
    def test_pipeline_is_allowed(self):
        self.assertIsNone(sd.evaluate(assumed("iod-terraform-pipeline", "Terraform/1.9.8")))

    def test_console_user_is_flagged(self):
        f = sd.evaluate(assumed("AWSReservedSSO_Developer_abc", "console.amazonaws.com", console=True))
        self.assertEqual(f["channel"], "console")

    def test_local_terraform_is_flagged(self):
        f = sd.evaluate(assumed("AWSReservedSSO_Developer_abc", "APN/1.0 HashiCorp/1.0 Terraform/1.9.8"))
        self.assertEqual(f["channel"], "terraform-outside-pipeline")

    def test_service_linked_role_ignored(self):
        d = assumed("AWSServiceRoleForAutoScaling")
        d["userIdentity"]["sessionContext"]["sessionIssuer"]["arn"] = "arn:aws:iam::1:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling"
        self.assertIsNone(sd.evaluate(d))

    def test_iam_user_flagged(self):
        d = assumed("x", "aws-cli/2.15")
        d["userIdentity"] = {"type": "IAMUser", "arn": "arn:aws:iam::1:user/bob"}
        self.assertEqual(sd.evaluate(d)["channel"], "aws-cli")

    def test_failed_call_ignored(self):
        d = assumed("someone")
        d["errorCode"] = "AccessDenied"
        self.assertIsNone(sd.evaluate(d))

    def test_read_only_call_ignored(self):
        d = assumed("someone")
        d["readOnly"] = True
        self.assertIsNone(sd.evaluate(d))

    def test_break_glass_allowed(self):
        self.assertIsNone(sd.evaluate(assumed("iod-break-glass", "aws-cli/2.15")))

    def test_aws_service_event_ignored(self):
        d = assumed("x")
        d["userIdentity"] = {"type": "AWSService", "invokedBy": "autoscaling.amazonaws.com"}
        self.assertIsNone(sd.evaluate(d))

    def test_invoked_by_service_ignored(self):
        d = assumed("someone")
        d["userIdentity"]["invokedBy"] = "cloudformation.amazonaws.com"
        self.assertIsNone(sd.evaluate(d))

    def test_plan_role_writing_is_flagged(self):
        # The read-only plan role should never write; if it does, alert.
        self.assertIsNotNone(sd.evaluate(assumed("iod-terraform-plan", "Terraform/1.9.8")))

    def test_root_user_flagged(self):
        d = assumed("x", "signin.amazonaws.com", console=True)
        d["userIdentity"] = {"type": "Root", "arn": "arn:aws:iam::111122223333:root"}
        f = sd.evaluate(d)
        self.assertEqual(f["principal"], "arn:aws:iam::111122223333:root")
        self.assertEqual(f["channel"], "console")

    def test_finding_lists_resources(self):
        d = assumed("dev")
        d["resources"] = [{"ARN": "arn:aws:s3:::rogue-bucket"}, {"type": "x"}]
        self.assertEqual(sd.evaluate(d)["resources"], ["arn:aws:s3:::rogue-bucket"])


class HandlerTest(unittest.TestCase):
    def setUp(self):
        self.sns, self.hub = FakeClient(), FakeClient()
        sd.boto3.client = lambda name: {"sns": self.sns, "securityhub": self.hub}[name]
        sd.SNS_TOPIC_ARN = "arn:aws:sns:eu-west-1:999999999999:iod-shadow-infra-alerts"
        sd.SECURITY_HUB = True

    def test_pipeline_event_sends_nothing(self):
        out = sd.handler({"detail": assumed("iod-terraform-pipeline")}, FakeContext())
        self.assertFalse(out["shadow"])
        self.assertEqual(self.sns.calls + self.hub.calls, [])

    def test_shadow_event_alerts_sns_and_security_hub(self):
        out = sd.handler({"detail": assumed("AWSReservedSSO_Dev", "console.amazonaws.com", console=True)}, FakeContext())
        self.assertTrue(out["shadow"])
        (_, msg), = self.sns.calls
        self.assertTrue(msg["Subject"].startswith("[iod] Shadow infra: CreateBucket"))
        self.assertLessEqual(len(msg["Subject"]), 100)
        (_, hub), = self.hub.calls
        finding = hub["Findings"][0]
        self.assertEqual(finding["Id"], "iod-shadow/e1")
        self.assertEqual(finding["Severity"]["Label"], "HIGH")
        self.assertEqual(finding["AwsAccountId"], "111122223333")
        self.assertIn("999999999999", finding["ProductArn"])
        self.assertLessEqual(len(finding["Description"]), 1024)

    def test_security_hub_can_be_disabled(self):
        sd.SECURITY_HUB = False
        sd.handler({"detail": assumed("dev")}, FakeContext())
        self.assertEqual(len(self.sns.calls), 1)
        self.assertEqual(self.hub.calls, [])


if __name__ == "__main__":
    unittest.main()
