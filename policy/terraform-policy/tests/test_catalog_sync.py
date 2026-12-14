"""The Terraform Policy files hold a copy of the catalog (tfpolicy cannot read files).
This fails if that copy drifts from registry/catalog.json.

Run: python3 -I policy/terraform-policy/tests/test_catalog_sync.py
"""

import json
import os
import re
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
POLICIES = os.path.join(os.path.dirname(HERE), "policies")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


class CatalogSyncTest(unittest.TestCase):
    def setUp(self):
        self.catalog = json.loads(read(os.path.join(ROOT, "registry", "catalog.json")))["iod"]
        self.modules_hcl = read(os.path.join(POLICIES, "setup", "modules.policy.hcl"))
        self.resources_hcl = read(os.path.join(POLICIES, "plan", "resources.policy.hcl"))

    def test_registry_prefix(self):
        self.assertIn(f'registry_prefix = "{self.catalog["registry_prefix"]}"', self.modules_hcl)

    def test_approved_modules_block(self):
        block = self.modules_hcl.split("# BEGIN CATALOG", 1)[1].split("# END CATALOG", 1)[0]
        found = {}
        for key, body in re.findall(r'"([^"]+)"\s*=\s*\{(.*?)\n\s*\}', block, re.S):
            mv = re.search(r'min_version\s*=\s*"([^"]+)"', body).group(1)
            bv = re.findall(r'"([^"]+)"', re.search(r"blocked_versions\s*=\s*\[(.*?)\]", body, re.S).group(1))
            found[key] = {"min_version": mv, "blocked_versions": bv}
        want = {k: {"min_version": v["min_version"], "blocked_versions": v["blocked_versions"]}
                for k, v in self.catalog["approved_modules"].items()}
        self.assertEqual(found, want)

    def test_approved_module_keys(self):
        keys = re.search(r"approved_module_keys\s*=\s*\[(.*?)\]", self.resources_hcl, re.S).group(1)
        self.assertEqual(sorted(re.findall(r'"([^"]+)"', keys)), sorted(self.catalog["approved_modules"]))

    def test_required_tags(self):
        tags = re.search(r"required_tags\s*=\s*\[(.*?)\]", self.resources_hcl, re.S).group(1)
        self.assertEqual(re.findall(r'"([^"]+)"', tags), self.catalog["required_tags"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
