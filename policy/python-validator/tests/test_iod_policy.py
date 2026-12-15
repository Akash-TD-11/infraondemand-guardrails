"""Tests for iod_policy.py (port of the former OPA policy_test.rego, plus CLI cases).

Run: python3 -I policy/python-validator/tests/test_iod_policy.py
"""

import copy
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
VALIDATOR_DIR = os.path.dirname(HERE)
ROOT = os.path.dirname(os.path.dirname(VALIDATOR_DIR))
sys.path.insert(0, VALIDATOR_DIR)

import iod_policy  # noqa: E402

REG = "app.terraform.io/infraondemand/"
RUN = "hcp/acme/payments-prod"

CATALOG = {
    "registry_prefix": REG,
    "required_tags": ["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"],
    "approved_modules": {"s3-bucket/aws": {"min_version": "1.4.0", "blocked_versions": ["1.4.1"]}},
}

GOOD_TAGS = {
    "iod-module": "s3-bucket/aws",
    "iod-module-version": "1.5.0",
    "iod-pipeline-run": RUN,
    "owner": "payments",
    "cost-center": "cc-1234",
    "environment": "prod",
}


def plan(source=REG + "s3-bucket/aws", version="1.5.0", address="module.data.aws_s3_bucket.this",
         module_address="module.data", tags=GOOD_TAGS, actions=("create",)):
    return {
        "configuration": {"root_module": {"module_calls": {"data": {"source": source, "version_constraint": version}}}},
        "resource_changes": [{
            "address": address,
            "module_address": module_address,
            "mode": "managed",
            "type": "aws_s3_bucket",
            "change": {"actions": list(actions), "after": {"bucket": "x", "tags": tags, "tags_all": tags}},
        }],
    }


def raw(actions, address="aws_s3_bucket.raw"):
    after = None if actions == ["delete"] else {"bucket": "x"}
    return {"configuration": {"root_module": {}},
            "resource_changes": [{"address": address, "mode": "managed", "type": "aws_s3_bucket",
                                  "change": {"actions": actions, "after": after}}]}


def tags_with(**kw):
    t = dict(GOOD_TAGS)
    t.update({k.replace("_", "-"): v for k, v in kw.items()})
    return t


class PolicyTest(unittest.TestCase):
    def all_denies(self, p, catalog=CATALOG, run=RUN):
        return iod_policy.evaluate(p, catalog, run)

    def assertDenied(self, p, *needles, run=RUN, catalog=CATALOG):
        errs = self.all_denies(p, catalog, run)
        self.assertTrue(any(all(n in e for n in needles) for e in errs), f"wanted {needles} in {errs}")

    # ----- modules -----
    def test_compliant_plan_passes(self):
        self.assertEqual(self.all_denies(plan()), [])

    def test_raw_resource_denied(self):
        self.assertDenied(raw(["create"]), "raw resources are not allowed")

    def test_raw_resource_delete_allowed(self):
        self.assertEqual(self.all_denies(raw(["delete"])), [])

    def test_update_of_raw_resource_denied(self):
        self.assertDenied(raw(["update"], "aws_s3_bucket.legacy"), "aws_s3_bucket.legacy")

    def test_no_op_raw_resource_ignored(self):
        self.assertEqual(self.all_denies(raw(["no-op"])), [])

    def test_public_module_denied(self):
        self.assertDenied(plan(source="terraform-aws-modules/s3-bucket/aws", version="4.1.0"), "is not the infraondemand registry")

    def test_git_fork_denied(self):
        self.assertDenied(plan(source="git::https://github.com/someone/fork.git?ref=main", version=None),
                          "is not the infraondemand registry")

    def test_uncatalogued_module_denied(self):
        self.assertDenied(plan(source=REG + "experimental/aws", version="0.1.0"), "not in the approved module catalog")

    def test_unpinned_version_denied(self):
        self.assertDenied(plan(version="~> 1.5"), "must be pinned exactly")

    def test_missing_version_denied(self):
        self.assertDenied(plan(version=None), "must be pinned exactly", "<none>")

    def test_old_version_denied(self):
        self.assertDenied(plan(version="1.3.9", tags=tags_with(iod_module_version="1.3.9")), "below the minimum")

    def test_blocked_version_denied(self):
        self.assertDenied(plan(version="= 1.4.1", tags=tags_with(iod_module_version="1.4.1")), "is blocked")

    def test_minimum_version_boundary_allowed(self):
        self.assertEqual(self.all_denies(plan(version="1.4.0", tags=tags_with(iod_module_version="1.4.0"))), [])

    def test_semver_compared_numerically(self):
        # "1.10.0" > "1.4.0" numerically, though not as strings
        self.assertEqual(self.all_denies(plan(version="1.10.0", tags=tags_with(iod_module_version="1.10.0"))), [])

    def test_exact_pin_with_equals_sign_allowed(self):
        self.assertEqual(self.all_denies(plan(version="= 1.5.0")), [])

    def test_external_data_source_denied(self):
        p = {"configuration": {"root_module": {"resources": [{"address": "data.external.x", "mode": "data", "type": "external"}]}},
             "resource_changes": []}
        self.assertDenied(p, "not allowed in business-team code")

    def test_null_resource_at_root_denied(self):
        p = {"configuration": {"root_module": {"resources": [{"address": "null_resource.x", "mode": "managed", "type": "null_resource"}]}},
             "resource_changes": []}
        self.assertDenied(p, "null_resource")

    def test_root_data_source_allowed(self):
        p = plan()
        p["configuration"]["root_module"]["resources"] = [{"address": "data.aws_caller_identity.me", "mode": "data", "type": "aws_caller_identity"}]
        self.assertEqual(self.all_denies(p), [])

    def test_one_bad_module_among_good_ones_denied(self):
        p = plan()
        p["configuration"]["root_module"]["module_calls"]["rogue"] = {"source": "github.com/someone/module", "version_constraint": None}
        errs = iod_policy.check_modules(p, CATALOG)
        self.assertEqual(len(errs), 1, errs)
        self.assertTrue(errs[0].startswith("module.rogue"))

    # ----- tags -----
    def test_missing_tags_denied(self):
        t = {k: v for k, v in GOOD_TAGS.items() if k not in ("cost-center", "owner")}
        self.assertDenied(plan(tags=t), "missing required tags", "cost-center")

    def test_wrong_pipeline_run_denied(self):
        self.assertDenied(plan(tags=tags_with(iod_pipeline_run="local")), "iod-pipeline-run is 'local'")

    def test_run_check_skipped_without_run_data(self):
        self.assertEqual(self.all_denies(plan(tags=tags_with(iod_pipeline_run="local")), run=None), [])

    def test_spoofed_module_tag_denied(self):
        self.assertDenied(plan(tags=tags_with(iod_module="vpc/aws")), "does not match module source")

    def test_counted_module_address_resolves(self):
        p = plan(address="module.data[0].aws_s3_bucket.this", module_address="module.data[0]",
                 tags=tags_with(iod_module_version="9.9.9"))
        self.assertDenied(p, "does not match pinned version")

    def test_nested_module_resource_traced_to_root_call(self):
        p = plan(address="module.data.module.inner.aws_s3_bucket.this", module_address="module.data.module.inner")
        self.assertEqual(self.all_denies(p), [])

    def test_for_each_module_key_resolves(self):
        p = plan(address='module.data["eu.west"].aws_s3_bucket.this', module_address='module.data["eu.west"]')
        self.assertEqual(self.all_denies(p), [])

    def test_untaggable_resource_ignored(self):
        p = plan()
        p["resource_changes"] = [{"address": "module.data.aws_s3_bucket_policy.this", "module_address": "module.data",
                                  "mode": "managed", "type": "aws_s3_bucket_policy",
                                  "change": {"actions": ["create"], "after": {"policy": "{}"}}}]
        self.assertEqual(self.all_denies(p), [])

    def test_tag_update_that_drops_provenance_denied(self):
        t = {k: v for k, v in GOOD_TAGS.items() if k != "iod-module"}
        self.assertDenied(plan(tags=t, actions=("update",)), "missing required tags")

    def test_denied_module_gives_one_clear_reason(self):
        # Unpinned or non-registry calls are denied by the module rules; no extra tag noise.
        for src, ver, want in [(REG + "s3-bucket/aws", "~> 1.5", "must be pinned"),
                               ("terraform-aws-modules/s3-bucket/aws", "4.1.0", "not the infraondemand registry")]:
            errs = self.all_denies(plan(source=src, version=ver))
            self.assertEqual(len(errs), 1, errs)
            self.assertIn(want, errs[0])

    def test_azure_resource_without_tags_all_passes(self):
        tags = tags_with(iod_module="storage-account/azurerm", iod_module_version="1.2.0")
        catalog = dict(CATALOG, approved_modules={"storage-account/azurerm": {"min_version": "1.2.0", "blocked_versions": []}})
        p = {"configuration": {"root_module": {"module_calls": {"st": {"source": REG + "storage-account/azurerm", "version_constraint": "1.2.0"}}}},
             "resource_changes": [{"address": "module.st.azurerm_storage_account.this", "module_address": "module.st", "mode": "managed",
                                   "type": "azurerm_storage_account", "change": {"actions": ["create"], "after": {"name": "x", "tags": tags}}}]}
        self.assertEqual(self.all_denies(p, catalog), [])

    def test_replace_is_checked(self):
        # A replacement shows as ["delete", "create"]; the create half must comply.
        p = plan(tags=tags_with(iod_module="vpc/aws"), actions=("delete", "create"))
        self.assertDenied(p, "does not match module source")

    def test_input_is_not_mutated(self):
        p = plan()
        before = copy.deepcopy(p)
        iod_policy.evaluate(p, CATALOG, RUN)
        self.assertEqual(p, before)


class CliTest(unittest.TestCase):
    """The CLI as the pipeline runs it, against the real registry/catalog.json."""

    CATALOG_FILE = os.path.join(ROOT, "registry", "catalog.json")

    def run_cli(self, p, *extra):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(p, f)
        try:
            r = subprocess.run([sys.executable, "-I", os.path.join(VALIDATOR_DIR, "iod_policy.py"), f.name,
                                "--catalog", self.CATALOG_FILE, *extra], capture_output=True, text=True)
            return r.returncode, r.stdout + r.stderr
        finally:
            os.unlink(f.name)

    def test_pass_exit_0(self):
        code, out = self.run_cli(plan(), "--pipeline-run", RUN)
        self.assertEqual(code, 0, out)

    def test_violation_exit_1_github_format(self):
        code, out = self.run_cli(plan(version="1.4.1", tags=tags_with(iod_module_version="1.4.1")), "--format", "github")
        self.assertEqual(code, 1, out)
        self.assertIn("::error title=iod-policy::module.data: version 1.4.1 is blocked", out)

    def test_json_format(self):
        code, out = self.run_cli(raw(["create"]), "--format", "json")
        self.assertEqual(code, 1)
        self.assertFalse(json.loads(out)["passed"])

    def test_bad_input_exit_2(self):
        code, out = self.run_cli(plan(version="1.x.0"), "--catalog", "/nonexistent.json")
        self.assertEqual(code, 2, out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
