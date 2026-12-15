#!/usr/bin/env python3
"""Layer 1 (Registry) demo: one catalog, two policy engines.

Each scenario is the module block a business team writes. It is checked by:
  1. the Python validator   policy/python-validator/iod_policy.py  (on the plan JSON)
  2. Terraform Policy        policy/terraform-policy/policies/setup  (tfpolicy, setup stage)
Both read their rules from registry/catalog.json.

Act 2 shows the platform team blocking a version in catalog.json, and how the
catalog-sync check forces the Terraform Policy copy to follow.

Run:  python3 -I demo/registry_demo.py [--pause] [--only A,C] [--tfpolicy PATH] [--no-act2]
Needs python3; Terraform Policy needs tfpolicy >= 0.5 (on PATH, $TFPOLICY or --tfpolicy).
Nothing outside a temporary folder is changed.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOG = os.path.join(ROOT, "registry", "catalog.json")
VALIDATOR = os.path.join(ROOT, "policy", "python-validator", "iod_policy.py")
TFP_DIR = os.path.join(ROOT, "policy", "terraform-policy")
REG = "app.terraform.io/infraondemand/"

SCENARIOS = [
    ("A", "Approved module, pinned", "The happy path: catalog module, exact version.",
     REG + "s3-bucket/aws", "1.5.0", True),
    ("B", "Public registry module", "A team grabs the popular community module instead.",
     "terraform-aws-modules/s3-bucket/aws", "4.1.0", False),
    ("C", "Forked git module", "A team forks our module and points at their copy.",
     "git::https://bitbucket.org/someone/terraform-aws-s3-bucket.git?ref=main", None, False),
    ("D", "In the registry, not in the catalog", "Published to the org registry, never approved.",
     REG + "experimental/aws", "0.1.0", False),
    ("E", "Version range instead of a pin", "'~> 1.5' would silently pick up new releases.",
     REG + "s3-bucket/aws", "~> 1.5", False),
    ("F", "Below the minimum version", "An old release from before the security baseline.",
     REG + "s3-bucket/aws", "1.3.9", False),
    ("G", "Blocked version", "1.4.1 has a known defect; the catalog blocks it.",
     REG + "s3-bucket/aws", "1.4.1", False),
]

# ---------- output ----------

COLOR = sys.stdout.isatty()


def c(code, s):
    return f"\033[{code}m{s}\033[0m" if COLOR else s


def banner(s):
    print("\n" + c("1;36", "=" * 78) + "\n" + c("1;36", s) + "\n" + c("1;36", "=" * 78))


def verdict(ok):
    return c("1;32", "ALLOWED") if ok else c("1;31", "DENIED ")


def pause(enabled):
    if enabled:
        try:
            input(c("2", "\n  [Enter] to continue "))
        except EOFError:
            pass


# ---------- engine 1: Python validator ----------

def plan_json(source, version):
    """The parts of `terraform show -json` the module rules read."""
    return {
        "format_version": "1.2",
        "configuration": {"root_module": {"module_calls": {
            "invoices_bucket": {"source": source, "version_constraint": version}}}},
        "resource_changes": [],
    }


def run_python(source, version, catalog=CATALOG):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(plan_json(source, version), f)
    try:
        p = subprocess.run([sys.executable, "-I", VALIDATOR, f.name, "--catalog", catalog],
                           capture_output=True, text=True)
    finally:
        os.unlink(f.name)
    msgs = [l[len("FAIL - "):] for l in p.stdout.splitlines() if l.startswith("FAIL - ")]
    return p.returncode == 0, msgs


# ---------- engine 2: Terraform Policy ----------

def run_tfpolicy(tfpolicy, source, version, policies_dir):
    if not tfpolicy:
        return None, ["tfpolicy not found: skipped (see --tfpolicy)"]
    tests = tempfile.mkdtemp(prefix="iod-demo-tests-")
    ver = "null" if version is None else json.dumps(version)
    with open(os.path.join(tests, "team.policytest.hcl"), "w") as f:
        f.write(textwrap.dedent(f"""\
            policytest {{
              targets = ["modules.policy.hcl"]
            }}
            module "team" "code" {{
              meta = {{
                source  = {json.dumps(source)}
                version = {ver}
                address = "module.invoices_bucket"
              }}
            }}
            """))
    try:
        p = subprocess.run([tfpolicy, "test", f"--policies={policies_dir}", f"--tests={tests}", "--evaluation-stage=setup"],
                           capture_output=True, text=True)
    finally:
        shutil.rmtree(tests, ignore_errors=True)
    out = re.sub(r"\x1b\[[0-9;]*m", "", p.stdout + p.stderr)
    ok = "# module.team... pass" in out.replace("\n", " ") or re.search(r"module\.team\.\.\.\s+pass", out) is not None
    # Policy messages sit between "├───" and the "on <file>" line of each diagnostic.
    msgs, grab, cur = [], False, ""
    for line in out.splitlines():
        body = line.strip("│ ").rstrip()
        if "├" in line:
            grab, cur = True, ""
            continue
        if grab:
            if body == "on" or body.startswith("on ") or line.strip() == "╵":
                if cur:
                    msgs.append(" ".join(cur.split()))
                grab = False
            else:
                cur += " " + body
    if not ok and not msgs:
        msgs = [l.strip() for l in out.splitlines() if "Error" in l][:3]
    return ok, msgs


# ---------- scenarios ----------

def show_code(source, version):
    lines = ['module "invoices_bucket" {', f'  source  = "{source}"']
    if version is not None:
        lines.append(f'  version = "{version}"')
    lines += ['  name    = "acme-payments-invoices"', "  iod     = local.iod", "}"]
    print(c("2", "  team repo: main.tf"))
    for l in lines:
        print("    " + c("33", l))


def show_engine(name, ok, msgs):
    if ok is None:
        print(f"  {name:<18} {c('2', 'SKIPPED')}  {msgs[0]}")
        return
    print(f"  {name:<18} {verdict(ok)}")
    for m in msgs:
        print("      " + c("2", "↳ ") + m)


def run_scenario(sc, tfpolicy, policies_dir, catalog=CATALOG):
    sid, title, story, source, version, expect = sc
    print("\n" + c("1", f"[{sid}] {title}") + c("2", f"  ({story})"))
    show_code(source, version)
    py_ok, py_msgs = run_python(source, version, catalog)
    tf_ok, tf_msgs = run_tfpolicy(tfpolicy, source, version, policies_dir)
    show_engine("Python validator", py_ok, py_msgs)
    show_engine("Terraform Policy", tf_ok, tf_msgs)
    agree = tf_ok is None or py_ok == tf_ok
    as_expected = py_ok == expect and (tf_ok is None or tf_ok == expect)
    return sid, title, expect, py_ok, tf_ok, agree and as_expected


def summary(rows):
    banner("Summary")
    print(f"  {'':3} {'Scenario':<38} {'Expected':<9} {'Python':<9} {'TF Policy':<9}")
    for sid, title, expect, py, tf, good in rows:
        fmt = lambda v: "-" if v is None else ("allow" if v else "deny")
        mark = c("32", "✓") if good else c("31", "✗")
        print(f"  {sid:<3} {title:<38} {fmt(expect):<9} {fmt(py):<9} {fmt(tf):<9} {mark}")
    return all(r[5] for r in rows)


# ---------- act 2 ----------

def act2(tfpolicy, do_pause):
    banner("Act 2: the platform team blocks s3-bucket/aws 1.5.0 (found a defect)")
    work = tempfile.mkdtemp(prefix="iod-demo-")
    try:
        # Same layout as the repo, so the real catalog-sync test runs unchanged.
        shutil.copytree(os.path.join(ROOT, "registry"), os.path.join(work, "registry"),
                        ignore=shutil.ignore_patterns(".terraform*", "tests"))
        shutil.copytree(TFP_DIR, os.path.join(work, "policy", "terraform-policy"),
                        ignore=shutil.ignore_patterns("__pycache__"))
        cat_path = os.path.join(work, "registry", "catalog.json")
        with open(cat_path) as f:
            cat = json.load(f)
        cat["iod"]["approved_modules"]["s3-bucket/aws"]["blocked_versions"].append("1.5.0")
        with open(cat_path, "w") as f:
            json.dump(cat, f, indent=2)
        print('\n  Step 1: one line in registry/catalog.json')
        print("    " + c("33", '"s3-bucket/aws": { "min_version": "1.4.0", "blocked_versions": ["1.4.1", "1.5.0"] }'))
        pause(do_pause)

        print("\n  Step 2: the Python validator reads catalog.json directly, so scenario A is denied at once")
        ok, msgs = run_python(REG + "s3-bucket/aws", "1.5.0", cat_path)
        show_engine("Python validator", ok, msgs)
        pause(do_pause)

        print("\n  Step 3: Terraform Policy holds a copy of the catalog. CI's catalog-sync test catches the drift:")
        sync = os.path.join(work, "policy", "terraform-policy", "tests", "test_catalog_sync.py")
        p = subprocess.run([sys.executable, "-I", sync], capture_output=True, text=True)
        failed = [l for l in p.stderr.splitlines() if l.startswith("FAIL:")]
        print(f"    catalog-sync: {c('1;31', 'FAILED') if p.returncode else c('1;32', 'passed')}"
              + (f"  ({failed[0][6:]})" if failed else ""))
        print(c("2", "    -> the pull request cannot merge until the policy copy is updated too"))
        pause(do_pause)

        print("\n  Step 4: update the copy in modules.policy.hcl, as the pull request would")
        mp = os.path.join(work, "policy", "terraform-policy", "policies", "setup", "modules.policy.hcl")
        with open(mp) as f:
            hcl = f.read()
        hcl = hcl.replace('blocked_versions = ["1.4.1"]', 'blocked_versions = ["1.4.1", "1.5.0"]', 1)
        with open(mp, "w") as f:
            f.write(hcl)
        p = subprocess.run([sys.executable, "-I", sync], capture_output=True, text=True)
        print(f"    catalog-sync: {c('1;32', 'passed') if p.returncode == 0 else c('1;31', 'FAILED')}")
        ok, msgs = run_tfpolicy(tfpolicy, REG + "s3-bucket/aws", "1.5.0", os.path.dirname(mp))
        show_engine("Terraform Policy", ok, msgs)
        print(c("2", "\n  Teams on 1.5.0 now see a clear error on their next plan and move to a fixed version."))
        print(c("2", "  (Demo ran in a temporary copy; the real catalog is unchanged.)"))
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Layer 1 registry demo: one catalog, two engines")
    ap.add_argument("--pause", action="store_true", help="wait for Enter between scenarios")
    ap.add_argument("--only", help="comma-separated scenario IDs, e.g. A,B,G")
    ap.add_argument("--tfpolicy", default=os.environ.get("TFPOLICY") or shutil.which("tfpolicy"))
    ap.add_argument("--no-act2", action="store_true")
    args = ap.parse_args(argv)
    if args.tfpolicy and not (os.path.isfile(args.tfpolicy) and os.access(args.tfpolicy, os.X_OK)):
        args.tfpolicy = shutil.which(args.tfpolicy)  # a bare name on PATH, or None to skip the column

    banner("Layer 1: Registry. One catalog, two policy engines")
    with open(CATALOG) as f:
        cat = json.load(f)["iod"]
    print(c("2", "  registry/catalog.json (single source of truth):"))
    for k, m in cat["approved_modules"].items():
        print(f"    {c('33', k):<35} min {m['min_version']:<7} blocked {m['blocked_versions'] or '-'}")
    print(c("2", f"  registry prefix: {cat['registry_prefix']}"))
    print(c("2", f"  Terraform Policy: {'tfpolicy at ' + args.tfpolicy if args.tfpolicy else 'tfpolicy NOT found, column will be skipped'}"))
    pause(args.pause)

    only = {s.strip().upper() for s in args.only.split(",")} if args.only else None
    rows = []
    for sc in SCENARIOS:
        if only and sc[0] not in only:
            continue
        rows.append(run_scenario(sc, args.tfpolicy, os.path.join(TFP_DIR, "policies", "setup")))
        pause(args.pause)
    good = summary(rows)
    if not args.no_act2:
        pause(args.pause)
        act2(args.tfpolicy, args.pause)
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())
