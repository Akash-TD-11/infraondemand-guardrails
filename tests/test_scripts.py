"""Tests for pipeline/scripts/*.sh. Run: python3 -I tests/test_scripts.py"""

import os
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS = os.path.join(ROOT, "pipeline", "scripts")
REF_MODULE = os.path.join(ROOT, "modules", "terraform-aws-s3-bucket")

GOOD_ROOT = """
terraform {
  backend "s3" {}
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.0" }
  }
}
variable "iod_pipeline_run" { type = string }
data "aws_caller_identity" "me" {}
module "data" {
  source  = "app.terraform.io/infraondemand/s3-bucket/aws"
  version = "1.5.0"
}
"""


def run(script, *args, env=None):
    e = dict(os.environ, **(env or {}))
    p = subprocess.run(["bash", os.path.join(SCRIPTS, script), *args], capture_output=True, text=True, env=e)
    return p.returncode, p.stdout + p.stderr


class TempDirTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.dir)

    def write(self, name, body):
        path = os.path.join(self.dir, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(textwrap.dedent(body))


class StaticChecksTest(TempDirTest):
    """pipeline/scripts/static-checks.sh: fast pre-plan checks on team repos."""

    def check(self):
        return run("static-checks.sh", self.dir)

    def test_TC_ST_01_compliant_repo_passes(self):
        self.write("main.tf", GOOD_ROOT)
        code, out = self.check()
        self.assertEqual(code, 0, out)

    def test_TC_ST_02_raw_resource_rejected(self):
        self.write("main.tf", GOOD_ROOT + 'resource "aws_s3_bucket" "raw" {}\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("raw 'resource' blocks are not allowed", out)

    def test_TC_ST_03_public_registry_module_rejected(self):
        self.write("main.tf", 'module "vpc" {\n  source = "terraform-aws-modules/vpc/aws"\n}\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("terraform-aws-modules/vpc/aws", out)

    def test_TC_ST_04_git_and_local_sources_rejected(self):
        self.write("main.tf", 'module "a" {\n  source = "git::https://github.com/x/y.git"\n}\nmodule "b" {\n  source = "./local"\n}\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("git::https://github.com/x/y.git", out)
        self.assertIn("'./local'", out)

    def test_TC_ST_05_provider_sources_not_mistaken_for_modules(self):
        self.write("main.tf", GOOD_ROOT)  # contains source = "hashicorp/aws"
        code, out = self.check()
        self.assertNotIn("hashicorp/aws", out)

    def test_TC_ST_06_local_exec_rejected(self):
        self.write("main.tf", GOOD_ROOT.replace('module "data" {', 'module "data" {\n  # provisioner "local-exec"'))
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("provisioners", out)

    def test_TC_ST_07_external_data_source_rejected(self):
        self.write("main.tf", GOOD_ROOT + 'data "external" "x" {\n  program = ["sh"]\n}\n')
        code, out = self.check()
        self.assertEqual(code, 1)

    def test_TC_ST_08_backend_with_settings_rejected(self):
        self.write("main.tf", GOOD_ROOT.replace('backend "s3" {}', 'backend "s3" {\n    bucket = "my-own"\n  }'))
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("backend must be an empty block", out)

    def test_TC_ST_09_nested_local_module_rejected(self):
        self.write("main.tf", GOOD_ROOT)
        self.write("modules/mine/main.tf", 'resource "aws_s3_bucket" "x" {}\n')
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("nested .tf files", out)

    def test_TC_ST_10_dot_terraform_ignored(self):
        self.write("main.tf", GOOD_ROOT)
        self.write(".terraform/modules/data/main.tf", 'resource "aws_s3_bucket" "x" {}\n')
        code, out = self.check()
        self.assertEqual(code, 0, out)

    def test_TC_ST_11_custom_registry_prefix(self):
        self.write("main.tf", 'module "a" {\n  source = "registry.corp.example/iod/s3/aws"\n}\n')
        code, _ = run("static-checks.sh", self.dir, env={"IOD_REGISTRY_PREFIX": "registry.corp.example/iod/"})
        self.assertEqual(code, 0)


class ModuleContractTest(TempDirTest):
    """pipeline/scripts/module-contract.sh: gate for approved modules."""

    def setUp(self):
        super().setUp()
        shutil.rmtree(self.dir)
        shutil.copytree(REF_MODULE, self.dir, ignore=shutil.ignore_patterns(".terraform*", ".github"))
        self.main = os.path.join(self.dir, "main.tf")

    def edit(self, old, new):
        with open(self.main) as f:
            s = f.read()
        self.assertIn(old, s)
        with open(self.main, "w") as f:
            f.write(s.replace(old, new))

    def contract(self, repo="terraform-aws-s3-bucket", tag=""):
        return run("module-contract.sh", self.dir, repo, tag)

    def test_TC_MC_01_reference_module_passes(self):
        code, out = self.contract(tag="v1.5.0")
        self.assertEqual(code, 0, out)

    def test_TC_MC_02_tag_must_match_version(self):
        code, out = self.contract(tag="v1.6.0")
        self.assertEqual(code, 1)
        self.assertIn("does not match local.module_version", out)

    def test_TC_MC_03_repo_name_must_follow_convention(self):
        code, out = self.contract(repo="s3-bucket-module")
        self.assertEqual(code, 1)
        self.assertIn("terraform-<provider>-<name>", out)

    def test_TC_MC_04_module_name_must_match_repo(self):
        code, out = self.contract(repo="terraform-aws-bucket")
        self.assertEqual(code, 1)
        self.assertIn("expected 'bucket/aws'", out)

    def test_TC_MC_05_resource_must_use_local_tags(self):
        self.edit("tags   = local.tags", 'tags   = { a = "b" }')
        code, out = self.contract()
        self.assertEqual(code, 1)
        self.assertIn("resource tags must use local.tags", out)

    def test_TC_MC_06_required_tag_must_be_stamped(self):
        self.edit('"iod-pipeline-run"   = var.iod.pipeline_run\n', "")
        code, out = self.contract()
        self.assertEqual(code, 1)
        self.assertIn("iod-pipeline-run", out)

    def test_TC_MC_07_iam_role_needs_boundary_and_path(self):
        with open(self.main, "a") as f:
            f.write('\nresource "aws_iam_role" "r" {\n  name = "x"\n  assume_role_policy = "{}"\n  tags = local.tags\n}\n')
        code, out = self.contract()
        self.assertEqual(code, 1)
        self.assertIn("permissions_boundary", out)
        self.assertIn("/iod-workload/", out)

    def test_TC_MC_08_provisioner_rejected(self):
        with open(self.main, "a") as f:
            f.write('\n# provisioner "local-exec" {}\n')
        code, out = self.contract()
        self.assertEqual(code, 1)
        self.assertIn("provisioners", out)

    def test_TC_MC_09_contract_tests_required(self):
        shutil.rmtree(os.path.join(self.dir, "tests"))
        code, out = self.contract()
        self.assertEqual(code, 1)
        self.assertIn("tftest.hcl", out)

    def test_TC_MC_10_version_must_be_semver(self):
        self.edit('module_version = "1.5.0"', 'module_version = "latest"')
        code, out = self.contract()
        self.assertEqual(code, 1)
        self.assertIn("X.Y.Z", out)


class InitScriptTest(TempDirTest):
    """pipeline/scripts/init.sh: platform-owned backend configuration."""

    def init(self, **env):
        # Fake terraform that records its arguments instead of running.
        fake = os.path.join(self.dir, "bin")
        os.makedirs(fake)
        log = os.path.join(self.dir, "args")
        with open(os.path.join(fake, "terraform"), "w") as f:
            f.write(f'#!/bin/sh\nprintf "%s\\n" "$@" > "{log}"\n')
        os.chmod(os.path.join(fake, "terraform"), 0o755)
        base = {"PATH": fake + os.pathsep + os.environ["PATH"], "GITHUB_REPOSITORY": "infraondemand/payments-infra", "IOD_ENV": "prod"}
        code, out = run("init.sh", env={**base, **env})
        args = []
        if os.path.exists(log):
            with open(log) as f:
                args = f.read().splitlines()
        return code, out, args

    def test_TC_IN_01_aws_backend_keyed_by_repo_and_env(self):
        code, out, args = self.init(CLOUD="aws", AWS_STATE_BUCKET_PREFIX="iod-tfstate", AWS_ACCOUNT_ID="111122223333", AWS_REGION="eu-west-1")
        self.assertEqual(code, 0, out)
        self.assertIn("-backend-config=bucket=iod-tfstate-111122223333", args)
        self.assertIn("-backend-config=key=infraondemand/payments-infra/prod/terraform.tfstate", args)
        self.assertIn("-backend-config=use_lockfile=true", args)

    def test_TC_IN_02_azure_backend_uses_team_container_and_oidc(self):
        code, out, args = self.init(CLOUD="azure", AZURE_STATE_RG="rg", AZURE_STATE_ACCOUNT="st", AZURE_TEAM="payments",
                                    AZURE_TENANT_ID="t", ARM_CLIENT_ID="c", ARM_SUBSCRIPTION_ID="s")
        self.assertEqual(code, 0, out)
        self.assertIn("-backend-config=container_name=tfstate-payments", args)
        self.assertIn("-backend-config=use_oidc=true", args)
        self.assertIn("-backend-config=use_azuread_auth=true", args)

    def test_TC_IN_03_unknown_cloud_fails(self):
        code, _, _ = self.init(CLOUD="gcp")
        self.assertNotEqual(code, 0)

    def test_TC_IN_04_missing_environment_fails(self):
        code, _, _ = self.init(CLOUD="aws", IOD_ENV="")
        self.assertNotEqual(code, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
