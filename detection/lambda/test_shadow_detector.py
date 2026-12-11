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


if __name__ == "__main__":
    unittest.main()
