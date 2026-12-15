"""Tests for repo_settings.py. No network: the API client is replaced by a fake.

Run: python3 -I guardrails/bitbucket/test_repo_settings.py
"""

import io
import json
import os
import sys
import unittest
from contextlib import redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)

import repo_settings as rs  # noqa: E402

with open(os.path.join(HERE, "repo-settings.json"), encoding="utf-8") as f:
    CFG = json.load(f)


def kinds(rules, pattern="main"):
    return {r["kind"]: r for r in rules if r["pattern"] == pattern}


class FakeBitbucket:
    def __init__(self, existing=None):
        self.ws = "infraondemand"
        self.existing = existing or {}
        self.calls = []

    def list_restrictions(self, repo):
        return self.existing.get(repo, [])

    def call(self, method, path, body=None):
        self.calls.append((method, path, body))


class DesiredTest(unittest.TestCase):
    def setUp(self):
        self.plan = rs.desired(CFG, ROOT)

    def test_module_repos_come_from_catalog(self):
        with open(os.path.join(ROOT, "registry", "catalog.json")) as f:
            repos = {m["repo"].split("/")[1] for m in json.load(f)["iod"]["approved_modules"].values()}
        self.assertTrue(repos <= set(self.plan), repos - set(self.plan))

    def test_platform_main_is_locked_down(self):
        k = kinds(self.plan["platform-guardrails"]["restrictions"])
        for kind in ("push", "force", "delete", "reset_pullrequest_approvals_on_change", "require_no_changes_requested", "enforce_merge_checks"):
            self.assertIn(kind, k)
        self.assertEqual(k["push"]["groups"], [], "nobody may push directly")
        self.assertEqual(k["require_approvals_to_merge"]["value"], 2)
        self.assertEqual(k["require_passing_builds_to_merge"]["value"], 1)
        self.assertEqual(k["restrict_merges"]["groups"], [{"slug": "iod-platform"}])
        self.assertEqual(k["require_default_reviewer_approvals_to_merge"]["value"], 1)

    def test_module_repos_writable_only_by_platform(self):
        # Bitbucket Cloud cannot protect tags, so write access is the control on v* releases.
        d = self.plan["terraform-aws-s3-bucket"]
        self.assertEqual(d["group_permissions"], {"iod-platform": "admin"})
        self.assertIn("restrict_merges", kinds(d["restrictions"]))

    def test_team_repos_need_review_and_build(self):
        k = kinds(self.plan["payments-infra"]["restrictions"])
        self.assertEqual(k["require_approvals_to_merge"]["value"], 1)
        self.assertEqual(k["require_passing_builds_to_merge"]["value"], 1)
        self.assertIn("force", k)
        self.assertIn("delete", k)


class PlanTest(unittest.TestCase):
    want = [rs.rule("require_approvals_to_merge", "main", 2), rs.rule("force", "main")]

    def test_creates_missing(self):
        self.assertEqual([a for a, _ in rs.plan_restrictions(self.want, [])], ["create", "create"])

    def test_no_change_when_matching(self):
        have = [dict(r, id=i) for i, r in enumerate(self.want)]
        self.assertEqual(rs.plan_restrictions(self.want, have), [])

    def test_updates_weakened_rule_in_place(self):
        have = [dict(rs.rule("require_approvals_to_merge", "main", 0), id=7), dict(rs.rule("force", "main"), id=8)]
        actions = rs.plan_restrictions(self.want, have)
        self.assertEqual(len(actions), 1)
        self.assertEqual(actions[0][0], "update")
        self.assertEqual(actions[0][1]["id"], 7)
        self.assertEqual(actions[0][1]["value"], 2)

    def test_user_exemption_is_removed(self):
        have = [dict(rs.rule("force", "main"), id=3, users=[{"uuid": "{someone}"}]),
                dict(rs.rule("require_approvals_to_merge", "main", 2), id=4)]
        self.assertEqual([(a, r["id"]) for a, r in rs.plan_restrictions(self.want, have)], [("update", 3)])

    def test_unmanaged_rules_left_alone(self):
        have = [dict(rs.rule("require_tasks_to_be_completed", "main"), id=9)]
        self.assertTrue(all(a == "create" for a, _ in rs.plan_restrictions(self.want, have)))


class ApplyTest(unittest.TestCase):
    def test_dry_run_calls_nothing(self):
        bb = FakeBitbucket()
        with redirect_stdout(io.StringIO()) as out:
            rs.apply(bb, rs.desired(CFG, ROOT), dry_run=True)
        self.assertEqual(bb.calls, [])
        self.assertIn("platform-guardrails: create push on main", out.getvalue())

    def test_apply_posts_and_sets_permissions(self):
        bb = FakeBitbucket()
        plan = {"platform-guardrails": rs.desired(CFG, ROOT)["platform-guardrails"]}
        with redirect_stdout(io.StringIO()):
            rs.apply(bb, plan, dry_run=False)
        posts = [c for c in bb.calls if c[0] == "POST"]
        self.assertEqual(len(posts), len(plan["platform-guardrails"]["restrictions"]))
        self.assertTrue(all(p[1] == "/repositories/infraondemand/platform-guardrails/branch-restrictions" for p in posts))
        self.assertIn(("PUT", "/repositories/infraondemand/platform-guardrails/permissions-config/groups/iod-platform", {"permission": "admin"}), bb.calls)

    def test_apply_without_token_fails(self):
        env = os.environ.pop("BITBUCKET_TOKEN", None)
        try:
            with redirect_stdout(io.StringIO()):
                code = rs.main(["--config", os.path.join(HERE, "repo-settings.json"), "--apply"])
        finally:
            if env is not None:
                os.environ["BITBUCKET_TOKEN"] = env
        self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
