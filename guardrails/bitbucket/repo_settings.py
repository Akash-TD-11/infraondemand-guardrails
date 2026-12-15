#!/usr/bin/env python3
"""Layer 3 - Bitbucket Cloud repository guardrails (replaces guardrails/github).

Applies branch restrictions and group permissions from repo-settings.json through
the Bitbucket Cloud REST API (2.0). Standard library only.

  platform-guardrails  Whoever can change main controls every team's policy
                       sets, credentials and workspaces (through guardrails/hcp),
                       so: no direct push, force push or delete; 2 approvals;
                       default-reviewer approval; passing build; merges only by
                       the platform group; approvals reset on new commits.
  terraform-* modules  Repos from registry/catalog.json. The HCP registry
                       publishes a version when a v* tag is pushed, and Bitbucket
                       Cloud cannot protect tags, so only the platform group gets
                       write access; everyone else reads. main needs review and
                       a passing module pipeline.
  team repos           No force push or delete on the deploy branches; review and
                       a passing static-checks build before merge (HCP Terraform
                       queues a run on merge).

Merge checks are only enforced (not just shown) on Bitbucket Cloud Premium.

Usage:
  python3 -I repo_settings.py --config repo-settings.json            # dry run: print plan
  BITBUCKET_TOKEN=... python3 -I repo_settings.py --config ... --apply
The token needs repository admin on every listed repo (a workspace access token
with repository:admin, or an app password / API token with the same scopes).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request

API = "https://api.bitbucket.org/2.0"

# kinds whose `value` is a number
VALUED = {"require_approvals_to_merge", "require_default_reviewer_approvals_to_merge", "require_passing_builds_to_merge"}


def rule(kind, pattern, value=None, groups=None):
    r = {"kind": kind, "branch_match_kind": "glob", "pattern": pattern, "users": [], "groups": [{"slug": g} for g in (groups or [])]}
    if value is not None:
        r["value"] = value
    return r


def protect(pattern, approvals, default_reviewer_approvals=0, merge_groups=None, no_push=True):
    """The restrictions every protected branch gets."""
    rules = [
        rule("force", pattern),
        rule("delete", pattern),
        rule("require_approvals_to_merge", pattern, approvals),
        rule("require_passing_builds_to_merge", pattern, 1),
        rule("reset_pullrequest_approvals_on_change", pattern),
        rule("require_no_changes_requested", pattern),
        rule("enforce_merge_checks", pattern),
    ]
    if no_push:
        rules.append(rule("push", pattern))  # nobody may push directly: PRs only
    if default_reviewer_approvals:
        rules.append(rule("require_default_reviewer_approvals_to_merge", pattern, default_reviewer_approvals))
    if merge_groups:
        rules.append(rule("restrict_merges", pattern, groups=merge_groups))
    return rules


def module_repos(cfg, root):
    path = os.path.join(root, cfg["module_repos"]["from_catalog"])
    with open(path, encoding="utf-8") as f:
        catalog = json.load(f)["iod"]
    return sorted(m["repo"].split("/", 1)[1] for m in catalog["approved_modules"].values())


def desired(cfg, root):
    """{repo_slug: {"restrictions": [...], "group_permissions": {...}, "default_reviewers": [...]}}"""
    out = {}
    pg = cfg["platform_group"]

    p = cfg["platform_repo"]
    out[p["slug"]] = {
        "restrictions": protect(p["branch"], p["approvals"], p.get("default_reviewer_approvals", 0), merge_groups=[pg]),
        "group_permissions": {pg: "admin"},
        "default_reviewers": p.get("default_reviewers", []),
    }

    m = cfg["module_repos"]
    for slug in module_repos(cfg, root):
        out[slug] = {
            "restrictions": protect(m["branch"], m["approvals"], m.get("default_reviewer_approvals", 0), merge_groups=[pg]),
            "group_permissions": {pg: "admin"},
            "default_reviewers": m.get("default_reviewers", []),
        }

    t = cfg["team_repos"]
    for slug in t["slugs"]:
        rules = []
        for b in t["branches"]:
            rules += protect(b, t["approvals"], no_push=True)
        out[slug] = {"restrictions": rules, "group_permissions": {pg: "admin"}, "default_reviewers": []}
    return out


def _key(r):
    return (r["kind"], r.get("branch_match_kind", "glob"), r["pattern"])


def _same(want, have):
    if want.get("value") != have.get("value"):
        return False
    gw = sorted(g["slug"] for g in want.get("groups", []))
    gh = sorted((g.get("slug") or "") for g in have.get("groups", []))
    uh = have.get("users", [])
    return gw == gh and not uh


def plan_restrictions(want, have):
    """Actions to make `have` (from the API) match `want`. Never deletes rules it does not manage."""
    existing = {_key(r): r for r in have}
    actions = []
    for w in want:
        h = existing.get(_key(w))
        if h is None:
            actions.append(("create", w))
        elif not _same(w, h):
            actions.append(("update", dict(w, id=h["id"])))
    return actions


# ---------- API ----------

class Bitbucket:
    def __init__(self, token, workspace):
        self.token, self.ws = token, workspace

    def call(self, method, path, body=None):
        req = urllib.request.Request(API + path, method=method,
                                     data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {self.token}", "Accept": "application/json",
                                              "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read()
            return json.loads(raw) if raw else None

    def list_restrictions(self, repo):
        url, out = f"/repositories/{self.ws}/{repo}/branch-restrictions?pagelen=100", []
        while url:
            page = self.call("GET", url)
            out += page.get("values", [])
            url = (page.get("next") or "").replace(API, "") or None
        return out


def apply(bb, plan, dry_run):
    for repo, d in plan.items():
        have = [] if dry_run else bb.list_restrictions(repo)
        for action, r in plan_restrictions(d["restrictions"], have):
            print(f"{repo}: {action} {r['kind']} on {r['pattern']}" + (f" = {r['value']}" if "value" in r else ""))
            if dry_run:
                continue
            body = {k: v for k, v in r.items() if k != "id"}
            if action == "create":
                bb.call("POST", f"/repositories/{bb.ws}/{repo}/branch-restrictions", body)
            else:
                bb.call("PUT", f"/repositories/{bb.ws}/{repo}/branch-restrictions/{r['id']}", body)
        for group, perm in d["group_permissions"].items():
            print(f"{repo}: group {group} = {perm}")
            if not dry_run:
                bb.call("PUT", f"/repositories/{bb.ws}/{repo}/permissions-config/groups/{group}", {"permission": perm})
        for reviewer in d["default_reviewers"]:
            print(f"{repo}: default reviewer {reviewer}")
            if not dry_run:
                bb.call("PUT", f"/repositories/{bb.ws}/{repo}/default-reviewers/{reviewer}")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--config", required=True)
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
                    help="repo root, for module_repos.from_catalog")
    ap.add_argument("--apply", action="store_true", help="call the API (default: dry run)")
    args = ap.parse_args(argv)

    with open(args.config, encoding="utf-8") as f:
        cfg = json.load(f)
    plan = desired(cfg, args.root)

    token = os.environ.get("BITBUCKET_TOKEN", "")
    if args.apply and not token:
        print("BITBUCKET_TOKEN is not set", file=sys.stderr)
        return 2
    try:
        apply(Bitbucket(token, cfg["workspace"]), plan, dry_run=not args.apply)
    except urllib.error.HTTPError as e:
        print(f"Bitbucket API error {e.code} on {e.url}: {e.read().decode(errors='replace')[:500]}", file=sys.stderr)
        return 1
    if not args.apply:
        print("dry run: nothing changed (pass --apply)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
