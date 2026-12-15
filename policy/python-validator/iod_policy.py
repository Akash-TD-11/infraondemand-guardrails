#!/usr/bin/env python3
"""Layer 2 - Pipeline policy, as a plain Python validator (replaces the OPA/conftest policies).

Reads `terraform show -json tfplan` and registry/catalog.json and checks:

  modules
    1. No raw managed resources outside a module (create/update). Deletes are allowed
       so teams can migrate existing raw resources into modules.
    2. No code-execution escape hatches at root (external, null_resource, terraform_data).
    3. Every module comes from the infraondemand private registry.
    4. ...and is in the approved catalog.
    5. Version is pinned exactly ("1.5.0" or "= 1.5.0").
    6. Version is at or above min_version and not in blocked_versions.
  tags
    7. Every taggable resource being created/updated has all required tags.
    8. iod-pipeline-run equals this pipeline's run (only when --pipeline-run is given).
    9. iod-module / iod-module-version match the root module call that created the resource
       (pinned registry calls only; other calls are already denied by rules 3-5).

Standard library only, so the pipeline needs nothing beyond python3.

Usage:
  python3 -I iod_policy.py plan.json --catalog registry/catalog.json \
      [--pipeline-run hcp/<org>/<workspace>] [--format text|github|json]
Exit codes: 0 pass, 1 policy violations, 2 bad input.
"""

from __future__ import annotations

import argparse
import json
import re
import sys

ESCAPE_HATCHES = ("external", "null_resource", "terraform_data")
CHANGING = {"create", "update"}
PIN_RE = re.compile(r"^=?\s*(\d+)\.(\d+)\.(\d+)$")
ROOT_CALL_RE = re.compile(r"^module\.([^.\[]+)")


# ---------- helpers ----------

def _semver(v: str) -> tuple[int, int, int]:
    m = PIN_RE.match(v.strip())
    if not m:
        raise ValueError(f"not a semantic version: {v!r}")
    return tuple(int(x) for x in m.groups())  # type: ignore[return-value]


def _version_of(call: dict) -> str:
    return (call.get("version_constraint") or "").lstrip("= ").strip()


def _pinned(call: dict) -> bool:
    vc = call.get("version_constraint")
    return isinstance(vc, str) and bool(PIN_RE.match(vc))


def _is_changing(rc: dict) -> bool:
    return rc.get("mode") == "managed" and bool(CHANGING.intersection(rc.get("change", {}).get("actions") or []))


def _after(rc: dict) -> dict:
    after = rc.get("change", {}).get("after")
    return after if isinstance(after, dict) else {}


def _taggable(rc: dict) -> bool:
    return "tags" in _after(rc)


def _effective_tags(rc: dict) -> dict:
    """AWS merges provider default_tags into tags_all; Azure only has tags."""
    after = _after(rc)
    for key in ("tags_all", "tags"):
        if isinstance(after.get(key), dict):
            return after[key]
    return {}


def _root_call(module_address: str | None) -> str | None:
    """'module.app[0].module.inner' -> 'app'"""
    m = ROOT_CALL_RE.match(module_address or "")
    return m.group(1) if m else None


# ---------- rules ----------

def check_modules(plan: dict, catalog: dict) -> list[str]:
    prefix = catalog["registry_prefix"]
    approved = catalog.get("approved_modules", {})
    root = plan.get("configuration", {}).get("root_module", {}) or {}
    errors: list[str] = []

    # 1. raw resources
    for rc in plan.get("resource_changes") or []:
        if _is_changing(rc) and not rc["address"].startswith("module."):
            errors.append(f"{rc['address']}: raw resources are not allowed; provision through an approved infraondemand module")

    # 2. escape hatches at root
    for r in root.get("resources") or []:
        if r.get("type") in ESCAPE_HATCHES:
            errors.append(f"{r['address']}: '{r['type']}' is not allowed in business-team code")

    # 3-6. module calls
    for name, call in sorted((root.get("module_calls") or {}).items()):
        source = call.get("source") or ""
        if not source.startswith(prefix):
            errors.append(f"module.{name}: source '{source}' is not the infraondemand registry ({prefix}...)")
            continue
        key = source[len(prefix):]
        entry = approved.get(key)
        if entry is None:
            errors.append(f"module.{name}: '{key}' is not in the approved module catalog")
        if not _pinned(call):
            got = call.get("version_constraint") or "<none>"
            errors.append(f"module.{name}: version must be pinned exactly (e.g. version = \"1.5.0\"), got '{got}'")
            continue
        if entry is None:
            continue
        version = _version_of(call)
        if _semver(version) < _semver(entry["min_version"]):
            errors.append(f"module.{name}: version {version} is below the minimum approved version {entry['min_version']}")
        if version in (entry.get("blocked_versions") or []):
            errors.append(f"module.{name}: version {version} is blocked (known defect or vulnerability)")

    return errors


def check_tags(plan: dict, catalog: dict, pipeline_run: str | None) -> list[str]:
    prefix = catalog["registry_prefix"]
    required = list(catalog.get("required_tags") or [])
    calls = (plan.get("configuration", {}).get("root_module", {}) or {}).get("module_calls") or {}
    errors: list[str] = []

    for rc in plan.get("resource_changes") or []:
        if not (_is_changing(rc) and _taggable(rc)):
            continue
        addr = rc["address"]
        tags = _effective_tags(rc)

        # 7. required tags
        missing = sorted(t for t in required if t not in tags)
        if missing:
            errors.append(f"{addr}: missing required tags {missing}")

        # 8. run tag must be this run (skipped locally, when no run is given)
        if pipeline_run is not None and "iod-pipeline-run" in tags and tags["iod-pipeline-run"] != pipeline_run:
            errors.append(f"{addr}: iod-pipeline-run is '{tags['iod-pipeline-run']}' but this run is '{pipeline_run}'")

        # 9. module tags must match the root module call. Only for pinned
        #    registry calls: anything else is already denied by the module rules.
        call = calls.get(_root_call(rc.get("module_address")) or "")
        if call is None or not (call.get("source") or "").startswith(prefix) or not _pinned(call):
            continue
        source = call["source"]
        expected_module = source[len(prefix):]
        if "iod-module" in tags and tags["iod-module"] != expected_module:
            errors.append(f"{addr}: iod-module tag '{tags['iod-module']}' does not match module source '{expected_module}'")
        expected_version = _version_of(call)
        if "iod-module-version" in tags and tags["iod-module-version"] != expected_version:
            errors.append(f"{addr}: iod-module-version tag '{tags['iod-module-version']}' does not match pinned version '{expected_version}'")

    return errors


def evaluate(plan: dict, catalog: dict, pipeline_run: str | None = None) -> list[str]:
    """All violations for a plan. `catalog` is the inner 'iod' object of catalog.json."""
    return check_modules(plan, catalog) + check_tags(plan, catalog, pipeline_run)


# ---------- CLI ----------

def _load(path: str) -> dict:
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="infraondemand pipeline policy for a Terraform plan")
    ap.add_argument("plan", help="output of `terraform show -json tfplan`")
    ap.add_argument("--catalog", required=True, help="registry/catalog.json")
    ap.add_argument("--pipeline-run", help="expected iod-pipeline-run value (hcp/<org>/<workspace>); omit to skip the run-tag check")
    ap.add_argument("--format", choices=("text", "github", "json"), default="text")
    args = ap.parse_args(argv)

    try:
        plan = _load(args.plan)
        catalog = _load(args.catalog)["iod"]
        errors = evaluate(plan, catalog, args.pipeline_run or None)
    except (OSError, ValueError, KeyError, TypeError) as e:
        print(f"iod-policy: cannot evaluate: {e}", file=sys.stderr)
        return 2

    if args.format == "json":
        print(json.dumps({"passed": not errors, "violations": errors}, indent=2))
    else:
        for msg in errors:
            print(f"::error title=iod-policy::{msg}" if args.format == "github" else f"FAIL - {msg}")
        print(f"iod-policy: {len(errors)} violation(s)" if errors else "iod-policy: plan passes all checks")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
