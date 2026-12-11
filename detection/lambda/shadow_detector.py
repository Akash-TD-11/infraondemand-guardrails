"""Flag AWS write API calls that did not come from the approved pipeline.

Input: a CloudTrail "AWS API Call via CloudTrail" event (forwarded by EventBridge).
Output: SNS alert and, optionally, a Security Hub finding for each shadow change.
"""

from __future__ import annotations

import json
import logging
import os
from datetime import datetime, timezone

import boto3

log = logging.getLogger()
log.setLevel(logging.INFO)

ALLOWED_ROLES = {r.strip() for r in os.environ.get("ALLOWED_ROLE_NAMES", "").split(",") if r.strip()}
SNS_TOPIC_ARN = os.environ.get("SNS_TOPIC_ARN", "")
SECURITY_HUB = os.environ.get("SECURITY_HUB", "false").lower() == "true"

# Writes made by AWS itself (service-linked roles, AWS services) are expected.
SERVICE_IDENTITY_TYPES = {"AWSService", "AWSAccount"}


def principal_role_name(identity: dict) -> str | None:
    """Return the IAM role name behind an assumed-role session, else None."""
    issuer = identity.get("sessionContext", {}).get("sessionIssuer", {})
    if issuer.get("type") == "Role":
        arn = issuer.get("arn", "")
        if ":role/aws-service-role/" in arn:
            return "aws-service-role"
        return issuer.get("userName") or arn.rsplit("/", 1)[-1]
    return None


def classify(detail: dict) -> str:
    """Describe how the change was made, for the alert text."""
    agent = (detail.get("userAgent") or "").lower()
    if detail.get("sessionCredentialFromConsole") == "true" or "console" in agent or agent.startswith("signin"):
        return "console"
    if "terraform" in agent:
        return "terraform-outside-pipeline"
    if "aws-cli" in agent:
        return "aws-cli"
    if "cloudformation" in agent:
        return "cloudformation"
    return "sdk/other"


def evaluate(detail: dict) -> dict | None:
    """Return a finding dict if the event is shadow infrastructure, else None."""
    if detail.get("readOnly") is True or detail.get("errorCode"):
        return None
    identity = detail.get("userIdentity", {})
    if identity.get("type") in SERVICE_IDENTITY_TYPES or detail.get("eventType") == "AwsServiceEvent":
        return None
    if identity.get("invokedBy", "").endswith(".amazonaws.com"):
        return None  # e.g. an ASG launching instances on the pipeline's behalf

    role = principal_role_name(identity)
    if role == "aws-service-role" or (role and role in ALLOWED_ROLES):
        return None

    return {
        "account": detail.get("recipientAccountId") or identity.get("accountId"),
        "region": detail.get("awsRegion"),
        "event_name": detail.get("eventName"),
        "event_source": detail.get("eventSource"),
        "event_id": detail.get("eventID"),
        "event_time": detail.get("eventTime"),
        "principal": identity.get("arn") or identity.get("principalId"),
        "identity_type": identity.get("type"),
        "channel": classify(detail),
        "source_ip": detail.get("sourceIPAddress"),
        "resources": [r.get("ARN") for r in detail.get("resources", []) if r.get("ARN")],
    }


def to_security_hub(f: dict, region: str, account: str) -> dict:
    now = datetime.now(timezone.utc).isoformat()
    return {
        "SchemaVersion": "2018-10-08",
        "Id": f"iod-shadow/{f['event_id']}",
        "ProductArn": f"arn:aws:securityhub:{region}:{account}:product/{account}/default",
        "GeneratorId": "iod-shadow-detector",
        "AwsAccountId": f["account"],
        "Types": ["Software and Configuration Checks/Policy/Shadow Infrastructure"],
        "CreatedAt": now,
        "UpdatedAt": now,
        "Severity": {"Label": "HIGH"},
        "Title": f"Infrastructure change outside the infraondemand pipeline: {f['event_name']}",
        "Description": (
            f"{f['principal']} called {f['event_source']}:{f['event_name']} via {f['channel']} "
            f"in {f['region']}. Only the Terraform pipeline using approved modules may provision infrastructure."
        )[:1024],
        "Resources": [{"Type": "Other", "Id": r} for r in (f["resources"] or [f"{f['event_source']}/{f['event_name']}"])][:32],
        "SourceUrl": f"https://{f['region']}.console.aws.amazon.com/cloudtrail/home?region={f['region']}#/events/{f['event_id']}",
    }


def handler(event, context):
    detail = event.get("detail", {})
    finding = evaluate(detail)
    if not finding:
        return {"shadow": False}

    log.warning("shadow change: %s", json.dumps(finding))

    if SNS_TOPIC_ARN:
        boto3.client("sns").publish(
            TopicArn=SNS_TOPIC_ARN,
            Subject=f"[iod] Shadow infra: {finding['event_name']} in {finding['account']}"[:100],
            Message=json.dumps(finding, indent=2),
        )

    if SECURITY_HUB:
        region = os.environ.get("AWS_REGION", finding["region"])
        account = context.invoked_function_arn.split(":")[4]
        boto3.client("securityhub").batch_import_findings(Findings=[to_security_hub(finding, region, account)])

    return {"shadow": True, "finding": finding}
