#!/usr/bin/env python3
"""Layer 1 (Registry) demo of the Python solution: policy/python-validator/iod_policy.py.

Shows the validator's real workflow on a team repo:
    terraform plan -out tfplan
    terraform show -json tfplan > plan.json
    python3 iod_policy.py plan.json --catalog registry/catalog.json
then the same seven registry scenarios as demo/registry_demo.py, a live catalog
change (no sync step: the validator reads catalog.json directly), and the
machine-readable output and exit codes CI uses.

The plan is real (reference module, fake AWS credentials, nothing is created).
The private registry is not reachable offline, so the module is installed from a
local copy and its registry source/version are written into the plan JSON,
which is exactly what a registry install shows. --quick skips terraform and
uses a hand-built plan JSON with the same shape.

Run:  python3 -I demo/python_validator_demo.py [--pause] [--only A,G] [--quick]
Nothing outside a temporary folder is changed, except Terraform's provider
cache (~/.terraform.d/plugin-cache, or $TF_PLUGIN_CACHE_DIR).
"""

from __future__ import annotations

import argparse
import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from registry_demo import CATALOG, REG, ROOT, SCENARIOS, VALIDATOR, banner, c, pause, show_code  # noqa: E402

MODULE = os.path.join(ROOT, "modules", "terraform-aws-s3-bucket")
RUN = "hcp/acme/payments-prod"

TEAM_TF = """
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
provider "aws" {
  region                      = "eu-west-1"
  access_key                  = "AKIAFAKEFAKEFAKEFAKE"
  secret_key                  = "fake"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}
variable "iod_pipeline_run" { type = string }
module "invoices_bucket" {
  source = "./mod" # stands in for the registry module
  name   = "acme-payments-invoices"
  iod = {
    pipeline_run = var.iod_pipeline_run
    owner        = "payments"
    cost_center  = "cc-1234"
    environment  = "prod"
  }
}
"""


def sh(cmd, cwd=None, env=None):
    p = subprocess.run(cmd, cwd=cwd, env=dict(os.environ, **(env or {})), capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


# ---------- the plan ----------

def real_plan(work):
    """One real terraform plan of a team repo using the reference module."""
    shutil.copytree(MODULE, os.path.join(work, "mod"), ignore=shutil.ignore_patterns("tests", ".terraform*"))
    with open(os.path.join(work, "main.tf"), "w") as f:
        f.write(TEAM_TF)
    # Terraform's standard plugin cache: only the first run downloads the AWS provider.
    cache = os.environ.get("TF_PLUGIN_CACHE_DIR") or os.path.expanduser("~/.terraform.d/plugin-cache")
    os.makedirs(cache, exist_ok=True)
    # Without a lock file Terraform ignores the cache unless told otherwise; this
    # workspace is thrown away after the demo, so that is safe here.
    env = {"TF_IN_AUTOMATION": "1", "TF_VAR_iod_pipeline_run": RUN, "TF_PLUGIN_CACHE_DIR": cache,
           "TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE": "true"}
    for cmd in (["terraform", "init", "-input=false", "-no-color"],
                ["terraform", "plan", "-input=false", "-no-color", "-refresh=false", "-out=tfplan"]):
        code, out = sh(cmd, cwd=work, env=env)
        if code:
            raise RuntimeError(f"{' '.join(cmd[:2])} failed:\n{out[-1500:]}")
    code, out = sh(["terraform", "show", "-json", "tfplan"], cwd=work)
    if code:
        raise RuntimeError("terraform show failed:\n" + out[-1500:])
    return json.loads(out)


def quick_plan():
    """Same shape as `terraform show -json`, for machines without terraform."""
    tags = {"iod-module": "s3-bucket/aws", "iod-module-version": "1.5.0", "iod-pipeline-run": RUN,
            "owner": "payments", "cost-center": "cc-1234", "environment": "prod"}
    return {
        "format_version": "1.2",
        "configuration": {"root_module": {"module_calls": {"invoices_bucket": {"source": "./mod"}}}},
        "resource_changes": [{
            "address": "module.invoices_bucket.aws_s3_bucket.this", "module_address": "module.invoices_bucket",
            "mode": "managed", "type": "aws_s3_bucket",
            "change": {"actions": ["create"], "after": {"bucket": "acme-payments-invoices", "tags": tags, "tags_all": tags}},
        }],
    }


def with_module(plan, source, version):
    """What the plan shows when the module comes from `source` at `version`.

    Our registry modules stamp their own name and the installed version into
    the tags. Third-party modules (public registry, forks) stamp nothing of ours.
    """
    p = copy.deepcopy(plan)
    call = p["configuration"]["root_module"]["module_calls"]["invoices_bucket"]
    call["source"] = source
    if version is None:
        call.pop("version_constraint", None)
    else:
        call["version_constraint"] = version
    ours = source.startswith(REG)
    installed = (version or "").lstrip("=~> ").strip()
    if installed.count(".") == 1:  # "~> 1.5" installs the newest 1.x, e.g. 1.5.0
        installed += ".0"
    for rc in p.get("resource_changes", []):
        after = rc.get("change", {}).get("after") or {}
        for key in ("tags", "tags_all"):
            t = after.get(key)
            if not isinstance(t, dict):
                continue
            if ours:
                t["iod-module"] = source[len(REG):]
                t["iod-module-version"] = installed
            else:
                for k in ("iod-module", "iod-module-version", "iod-pipeline-run"):
                    t.pop(k, None)
    return p


# ---------- the validator ----------

def validate(plan, catalog, work, fmt="text", label="plan.json"):
    path = os.path.join(work, label)
    with open(path, "w") as f:
        json.dump(plan, f)
    cmd = [sys.executable, "-I", VALIDATOR, path, "--catalog", catalog, "--pipeline-run", RUN, "--format", fmt]
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout.strip(), p.stderr.strip()


def show_command(catalog_label="registry/catalog.json"):
    print(c("2", "  $ ") + c("36", f"python3 iod_policy.py plan.json --catalog {catalog_label} --pipeline-run {RUN}"))


def show_result(code, out):
    for line in out.splitlines():
        if line.startswith("FAIL - "):
            print("    " + c("31", "FAIL") + " - " + line[7:])
        else:
            print("    " + (c("32", line) if code == 0 else c("2", line)))
    meaning = {0: c("1;32", "exit 0  ALLOWED"), 1: c("1;31", "exit 1  DENIED"), 2: c("1;33", "exit 2  cannot evaluate")}
    print("    " + meaning.get(code, f"exit {code}"))


def main(argv=None):
    ap = argparse.ArgumentParser(description="Python validator demo for Layer 1 (registry)")
    ap.add_argument("--pause", action="store_true", help="wait for Enter between steps")
    ap.add_argument("--only", help="comma-separated scenario IDs, e.g. A,B,G")
    ap.add_argument("--quick", action="store_true", help="skip terraform; use a hand-built plan JSON")
    args = ap.parse_args(argv)

    work = tempfile.mkdtemp(prefix="iod-pydemo-")
    rows = []
    try:
        banner("The Python solution: policy/python-validator/iod_policy.py")
        print("  - Plain Python 3, standard library only: nothing to install, runs anywhere")
        print("  - Input: the plan JSON from `terraform show -json` + registry/catalog.json")
        print("  - Output: one clear line per violation; exit 0 allowed, 1 denied, 2 bad input")
        with open(CATALOG) as f:
            cat = json.load(f)["iod"]
        print(c("2", "\n  registry/catalog.json:"))
        for k, m in cat["approved_modules"].items():
            print(f"    {c('33', k):<35} min {m['min_version']:<7} blocked {m['blocked_versions'] or '-'}")
        pause(args.pause)

        use_tf = not args.quick and shutil.which("terraform")
        banner("Step 1: " + ("a real terraform plan of a team repo" if use_tf else "the team's plan (hand-built JSON, same shape)"))
        if use_tf:
            print(c("2", "  $ ") + c("36", "terraform plan -out tfplan && terraform show -json tfplan > plan.json"))
            print(c("2", "    (first run downloads the AWS provider; fake credentials, nothing is created)"))
            try:
                plan = real_plan(work)
            except RuntimeError as e:
                print(c("33", f"  terraform failed, falling back to --quick:\n  {str(e)[:300]}"))
                plan = quick_plan()
                use_tf = False
        else:
            print(c("2", "  --quick (or no terraform): using a hand-built plan JSON with the same shape"))
            plan = quick_plan()
        n = len(plan.get("resource_changes", []))
        print(f"  plan: {n} resource change(s), e.g. " + ", ".join(rc["address"] for rc in plan["resource_changes"][:3]))
        print(c("2", "\n  What the registry rules read from plan.json:"))
        call = with_module(plan, REG + "s3-bucket/aws", "1.5.0")["configuration"]["root_module"]["module_calls"]["invoices_bucket"]
        sample = {"configuration": {"root_module": {"module_calls": {"invoices_bucket": {
            "source": call["source"], "version_constraint": call["version_constraint"], "...": "..."}}}}}
        for line in json.dumps(sample, indent=2).splitlines():
            print("    " + c("33", line))
        print(c("2", "  Every module call the team wrote, with its source and version constraint."))
        pause(args.pause)

        banner("Step 2: seven things a team might write")
        only = {s.strip().upper() for s in args.only.split(",")} if args.only else None
        for sid, title, story, source, version, expect in SCENARIOS:
            if only and sid not in only:
                continue
            print("\n" + c("1", f"[{sid}] {title}") + c("2", f"  ({story})"))
            show_code(source, version)
            show_command()
            code, out, err = validate(with_module(plan, source, version), CATALOG, work)
            show_result(code, out or err)
            rows.append((sid, title, expect, code == 0))
            pause(args.pause)

        banner("Summary")
        for sid, title, expect, ok in rows:
            mark = c("32", "✓") if ok == expect else c("31", "✗")
            print(f"  {sid}  {title:<40} {'allowed' if ok else 'denied':<8} {mark}")
        pause(args.pause)

        banner("Step 3: the platform team blocks 1.5.0. No deploy, no sync")
        tmp_cat = os.path.join(work, "catalog.json")
        cat_full = json.load(open(CATALOG))
        cat_full["iod"]["approved_modules"]["s3-bucket/aws"]["blocked_versions"].append("1.5.0")
        json.dump(cat_full, open(tmp_cat, "w"), indent=2)
        print("  One line in catalog.json:")
        print("    " + c("33", '"blocked_versions": ["1.4.1", "1.5.0"]'))
        print("  The same plan that was allowed in scenario A:")
        show_command("catalog.json (edited copy)")
        code, out, err = validate(with_module(plan, REG + "s3-bucket/aws", "1.5.0"), tmp_cat, work)
        show_result(code, out or err)
        print(c("2", "  The validator reads catalog.json on every run, so the change applies on the next plan."))
        pause(args.pause)

        banner("Step 4: built for pipelines. JSON output and exit codes")
        print(c("2", "  $ ") + c("36", "python3 iod_policy.py plan.json --catalog registry/catalog.json --format json"))
        code, out, _ = validate(with_module(plan, REG + "s3-bucket/aws", "1.4.1"), CATALOG, work, fmt="json")
        for line in out.splitlines():
            print("    " + c("33", line))
        print(f"    exit {code}")
        broken = os.path.join(work, "broken.json")
        open(broken, "w").write("{ not json")
        p = subprocess.run([sys.executable, "-I", VALIDATOR, broken, "--catalog", CATALOG], capture_output=True, text=True)
        print(c("2", "\n  A broken plan file is never treated as a pass:"))
        print("    " + c("2", p.stderr.strip()[:120]))
        print(f"    exit {p.returncode}")
        print(c("2", "\n  Any CI system can gate on the exit code: Bitbucket Pipelines, Jenkins, an HCP run task."))
    finally:
        shutil.rmtree(work, ignore_errors=True)
        print(c("2", "\n  (Ran in a temporary folder; the real catalog is unchanged.)"))
    return 0 if all(ok == expect for _, _, expect, ok in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
