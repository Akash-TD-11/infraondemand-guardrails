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

    def test_TC_ST_08_backend_block_rejected(self):
        self.write("main.tf", GOOD_ROOT.replace("terraform {", 'terraform {\n  backend "s3" {}'))
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("backend and cloud blocks are not allowed", out)

    def test_TC_ST_08b_cloud_block_rejected(self):
        self.write("main.tf", GOOD_ROOT.replace("terraform {", 'terraform {\n  cloud {\n    organization = "mine"\n  }'))
        code, out = self.check()
        self.assertEqual(code, 1)
        self.assertIn("backend and cloud blocks are not allowed", out)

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


if __name__ == "__main__":
    unittest.main(verbosity=2)
