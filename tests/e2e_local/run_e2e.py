"""Local run of the end-to-end cases in TEST_CASES.md that need no cloud account.

Each case runs the same steps the pipeline runs (input validation, static checks,
terraform plan + show -json, conftest with the real catalog), on a throwaway team
repo. The plan is real: it comes from the reference module with a fake-credential
AWS provider (nothing is created; plan makes no AWS calls for new resources).
The module source is local, so after `terraform show -json` the harness writes the
registry source/version into the plan JSON, which is what a registry install shows.

Needs: terraform, conftest (or opa), bash. Downloads the hashicorp/aws provider once.
Run:   python3 -I tests/e2e_local/run_e2e.py [report.md]
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCRIPTS = os.path.join(ROOT, "pipeline", "scripts")
POLICY = os.path.join(ROOT, "policy", "terraform")
CATALOG = os.path.join(ROOT, "registry", "catalog.json")
MODULE = os.path.join(ROOT, "modules", "terraform-aws-s3-bucket")
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "terraform-provision.yml")
REGISTRY = "app.terraform.io/infraondemand/"
RUN_42 = "https://github.com/acme/payments/actions/runs/42/attempts/1"

PROVIDER = """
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
"""

MODULE_CALL = """
module "invoices_bucket" {
  source = "./mod"
  name   = "acme-payments-invoices-prod"
  iod = {
    pipeline_run = var.iod_pipeline_run
    owner        = "payments"
    cost_center  = "cc-1234"
    environment  = "prod"
  }
}
"""

# What a team's root module looks like in its repo (input to static checks).
TEAM_REPO = """
terraform {
  backend "s3" {}
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}
variable "iod_pipeline_run" { type = string }
module "invoices_bucket" {
  source  = "app.terraform.io/infraondemand/s3-bucket/aws"
  version = "1.5.0"
  name    = "acme-payments-invoices-prod"
  iod     = { pipeline_run = var.iod_pipeline_run, owner = "payments", cost_center = "cc-1234", environment = "prod" }
}
"""

results = []


def sh(cmd, cwd=None, env=None):
    p = subprocess.run(cmd, cwd=cwd, env=dict(os.environ, **(env or {})), capture_output=True, text=True)
    return p.returncode, (p.stdout + p.stderr).strip()


def record(case, title, expected, ok, evidence):
    results.append((case, title, expected, "PASS" if ok else "FAIL", evidence))
    print(f"{'PASS' if ok else 'FAIL'}  {case}  {title}")


def first_error(out, want=""):
    """The error line to quote as evidence: the one containing `want` if any."""
    m = re.findall(r"::error[^:]*::(.*)|^FAIL - [^-]+ - (.*)$", out, re.M)
    lines = [a or b for a, b in m]
    hit = [l for l in lines if want and want in l]
    return (hit or lines or out.splitlines()[-1:] or [""])[0]


# ---------- static checks (Layer 2, before plan) ----------

def static_case(case, title, extra, expect_msg):
    d = tempfile.mkdtemp()
    try:
        with open(os.path.join(d, "main.tf"), "w") as f:
            f.write(TEAM_REPO + textwrap.dedent(extra))
        code, out = sh(["bash", os.path.join(SCRIPTS, "static-checks.sh"), d])
        ok = code == 1 and expect_msg in out
        record(case, title, f"static check fails: \"{expect_msg}\"", ok, f"exit {code}: {first_error(out, expect_msg)}")
    finally:
        shutil.rmtree(d)


# ---------- real plan + conftest ----------

class Plan:
    """One terraform workspace; reused across cases (init is the slow part)."""

    def __init__(self):
        self.dir = tempfile.mkdtemp()
        shutil.copytree(MODULE, os.path.join(self.dir, "mod"), ignore=shutil.ignore_patterns("tests", ".github", ".terraform*"))
        code, out = sh(["terraform", "init", "-input=false", "-no-color"], cwd=self.dir, env={"TF_IN_AUTOMATION": "1"}) if self.write(MODULE_CALL) else (1, "")
        if code:
            raise SystemExit("terraform init failed:\n" + out)

    def write(self, body):
        with open(os.path.join(self.dir, "main.tf"), "w") as f:
            f.write(PROVIDER + body)
        return True

    def plan(self, run_url, body=MODULE_CALL, state=None, source=REGISTRY + "s3-bucket/aws", version="1.5.0"):
        self.write(body)
        sp = os.path.join(self.dir, "terraform.tfstate")
        if os.path.exists(sp):
            os.remove(sp)
        if state:
            with open(sp, "w") as f:
                json.dump(state, f)
        code, out = sh(["terraform", "plan", "-input=false", "-no-color", "-refresh=false", "-out=tfplan"],
                       cwd=self.dir, env={"TF_VAR_iod_pipeline_run": run_url})
        if code:
            raise SystemExit("terraform plan failed:\n" + out)
        _, js = sh(["terraform", "show", "-json", "tfplan"], cwd=self.dir)
        p = json.loads(js)
        for call in p["configuration"]["root_module"].get("module_calls", {}).values():
            call["source"], call["version_constraint"] = source, version
        return p

    def conftest(self, plan, pipeline_run=RUN_42):
        pj, rj = os.path.join(self.dir, "plan.json"), os.path.join(self.dir, "iod-run.json")
        json.dump(plan, open(pj, "w"))
        json.dump({"iod_run": {"pipeline_run": pipeline_run}}, open(rj, "w"))
        return sh(["conftest", "test", pj, "--policy", POLICY, "--data", CATALOG, "--data", rj,
                   "--namespace", "terraform.iod.modules", "--namespace", "terraform.iod.tags", "--no-color"])


def policy_case(tf, case, title, plan, expect_msg, pipeline_run=RUN_42):
    code, out = tf.conftest(plan, pipeline_run)
    ok = code != 0 and expect_msg in out
    record(case, title, f"policy fails: \"{expect_msg}\"", ok, f"exit {code}: {first_error(out, expect_msg)}")


# ---------- workflow steps ----------

def workflow_step_script(step_name):
    """Return the `run: |` body of a named step in the reusable workflow."""
    lines = open(WORKFLOW).read().splitlines()
    i = next(n for n, l in enumerate(lines) if l.strip() == f"- name: {step_name}")
    j = next(n for n in range(i, len(lines)) if lines[n].strip() == "run: |")
    indent = len(lines[j + 1]) - len(lines[j + 1].lstrip())
    body = []
    for l in lines[j + 1:]:
        if l.strip() and len(l) - len(l.lstrip()) < indent:
            break
        body.append(l[indent:])
    return "\n".join(body)


def main():
    report = sys.argv[1] if len(sys.argv) > 1 else None
    for tool in ("terraform", "conftest", "bash"):
        if not shutil.which(tool):
            raise SystemExit(f"{tool} not on PATH")

    tf = Plan()
    try:
        # E2E-01: approved module, full plan-stage pipeline
        d = tempfile.mkdtemp()
        open(os.path.join(d, "main.tf"), "w").write(TEAM_REPO)
        sc, so = sh(["bash", os.path.join(SCRIPTS, "static-checks.sh"), d])
        shutil.rmtree(d)
        good = tf.plan(RUN_42)
        pc, po = tf.conftest(good)
        n = len(good["resource_changes"])
        record("E2E-01", "Approved module, AWS (plan stage)", "static checks + policy pass",
               sc == 0 and pc == 0, f"static exit {sc}; real plan of {n} resources; conftest exit {pc}: {po.splitlines()[-1]}")

        # E2E-02: provenance tags on the planned bucket
        want = {"iod-module": "s3-bucket/aws", "iod-module-version": "1.5.0", "iod-pipeline-run": RUN_42,
                "owner": "payments", "cost-center": "cc-1234", "environment": "prod"}
        bucket = next(r for r in good["resource_changes"] if r["type"] == "aws_s3_bucket")
        got = bucket["change"]["after"]["tags_all"]
        record("E2E-02", "Provenance tags (planned values)", "all 6 tags with module, version, run URL",
               got == want, json.dumps(got))

        # E2E-05: delete a raw resource from state while adding the module
        state = {"version": 4, "terraform_version": "1.9.8", "serial": 1, "lineage": "e2e", "outputs": {},
                 "resources": [{"mode": "managed", "type": "aws_s3_bucket", "name": "legacy",
                                "provider": "provider[\"registry.terraform.io/hashicorp/aws\"]",
                                "instances": [{"schema_version": 0, "attributes": {"id": "legacy-bucket", "bucket": "legacy-bucket"}}]}]}
        mig = tf.plan(RUN_42, state=state)
        acts = {r["address"]: r["change"]["actions"] for r in mig["resource_changes"]}
        pc, po = tf.conftest(mig)
        record("E2E-05", "Migrate raw resource (delete allowed)", "policy allows the delete of the raw resource",
               acts.get("aws_s3_bucket.legacy") == ["delete"] and pc == 0,
               f"aws_s3_bucket.legacy {acts.get('aws_s3_bucket.legacy')}; conftest exit {pc}")

        # Layer 2: static checks
        static_case("E2E-10", "Raw resource", 'resource "aws_s3_bucket" "x" {}\n', "raw 'resource' blocks are not allowed")
        static_case("E2E-11", "Public module", 'module "p" {\n  source = "terraform-aws-modules/s3-bucket/aws"\n}\n',
                    "'terraform-aws-modules/s3-bucket/aws' is not from")
        static_case("E2E-12", "Forked git module", 'module "f" {\n  source = "git::https://github.com/me/fork.git"\n}\n',
                    "'git::https://github.com/me/fork.git' is not from")

        # Layer 2: policy on the real plan
        policy_case(tf, "E2E-13", "Unpinned version", tf.plan(RUN_42, version="~> 1.5"), "must be pinned")
        policy_case(tf, "E2E-14", "Blocked version", tf.plan(RUN_42, version="1.4.1"), "is blocked")
        policy_case(tf, "E2E-15", "Module not in catalog", tf.plan(RUN_42, source=REGISTRY + "experimental/aws"),
                    "not in the approved module catalog")
        # Team hard-codes run 1; the pipeline's real run is 42.
        policy_case(tf, "E2E-16", "Spoof run tag", tf.plan("https://github.com/acme/payments/actions/runs/1/attempts/1"),
                    "iod-pipeline-run")
        # Raw resource that slipped past static checks (e.g. generated config) is still caught on the plan.
        raw = tf.plan(RUN_42, body=MODULE_CALL + 'resource "aws_sqs_queue" "raw" {\n  name = "x"\n}\n')
        policy_case(tf, "E2E-10b", "Raw resource, caught again at plan", raw, "raw resources are not allowed")

        d = tempfile.mkdtemp()
        open(os.path.join(d, "main.tf"), "w").write(TEAM_REPO.replace('backend "s3" {}', 'backend "s3" {\n    bucket = "mine"\n  }'))
        code, out = sh(["bash", os.path.join(SCRIPTS, "static-checks.sh"), d])
        shutil.rmtree(d)
        record("E2E-17", "Backend override", "static check fails: \"backend must be an empty block\"",
               code == 1 and "backend must be an empty block" in out, f"exit {code}: {first_error(out)}")
        static_case("E2E-18", "Code execution (external data source)", 'data "external" "x" {\n  program = ["sh"]\n}\n',
                    "external data source are not allowed")
        static_case("E2E-18b", "Code execution (local-exec)",
                    'resource "terraform_data" "x" {\n  provisioner "local-exec" {\n    command = "id"\n  }\n}\n',
                    "provisioners and the external data source are not allowed")

        # E2E-19: the real "Validate inputs" step from the workflow, with an injection attempt
        script = workflow_step_script("Validate inputs")
        marker = os.path.join(tf.dir, "pwned")
        env = {"CLOUD": "aws", "IOD_ENV": f"dev; touch {marker}", "AWS_ACCOUNT_ID": "123456789012", "AWS_REGION": "eu-west-1"}
        code, out = sh(["bash", "-c", script], env=env)
        good_code, _ = sh(["bash", "-c", script], env=dict(env, IOD_ENV="dev"))
        record("E2E-19", "Script injection in environment input", "\"Validate inputs\" fails; nothing executes",
               code == 1 and not os.path.exists(marker) and good_code == 0,
               f"exit {code}: {first_error(out)}; marker file created: {os.path.exists(marker)}; clean input exit {good_code}")

        # E2E-22: apply job only on main, never on PRs (configuration check, not a live run)
        wf = open(WORKFLOW).read()
        apply = wf[wf.index("\n  apply:"):]
        cond = re.search(r"^\s+if:\s*(.+)$", apply, re.M).group(1)
        record("E2E-22", "Feature branch apply (workflow config)", "apply job gated to main, not PRs, needs environment",
               "github.ref == 'refs/heads/main'" in cond and "pull_request" in cond and "environment:" in apply,
               f"apply if: {cond}")

        # E2E-63: release tag that does not match local.module_version
        code, out = sh(["bash", os.path.join(SCRIPTS, "module-contract.sh"), MODULE, "terraform-aws-s3-bucket", "v1.6.0"])
        ok_code, _ = sh(["bash", os.path.join(SCRIPTS, "module-contract.sh"), MODULE, "terraform-aws-s3-bucket", "v1.5.0"])
        record("E2E-63", "Module released with wrong version", "module contract check fails",
               code == 1 and "does not match local.module_version" in out and ok_code == 0,
               f"v1.6.0 exit {code}: {first_error(out)}; v1.5.0 exit {ok_code}")
    finally:
        shutil.rmtree(tf.dir, ignore_errors=True)

    passed = sum(r[3] == "PASS" for r in results)
    print(f"\n{passed}/{len(results)} passed")
    if report:
        _, tfv = sh(["terraform", "version"])
        _, cv = sh(["conftest", "--version"])
        with open(report, "w") as f:
            f.write("| Case | Scenario | Expected | Result | Evidence |\n|---|---|---|---|---|\n")
            for c, t, e, r, ev in results:
                ev = ev.replace("|", "\\|").replace("\n", " ")
                f.write(f"| {c} | {t} | {e} | **{r}** | `{ev[:300]}` |\n")
            f.write(f"\n{passed}/{len(results)} passed. Tools: {tfv.splitlines()[0]}; {cv.splitlines()[0]}\n")
    sys.exit(0 if passed == len(results) else 1)


if __name__ == "__main__":
    main()
