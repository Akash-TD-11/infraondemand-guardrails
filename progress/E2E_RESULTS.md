# End-to-end test results (local run)

Run on **13 Dec 2026**: **15 of the 45** end-to-end cases in [`TEST_CASES.md`](../TEST_CASES.md) can run without a cloud account. All 15 were run, plus 2 extra variants: **17 / 17 pass**. The other 30 need a real AWS organisation, Azure tenant or GitHub organisation and have **not** been run.

Re-run: `make e2e-local` (needs `terraform` and `conftest`; downloads the `hashicorp/aws` provider once).

## How these were run

The harness is [`tests/e2e_local/run_e2e.py`](../tests/e2e_local/run_e2e.py). For each case it builds a throwaway team repo and runs the pipeline's own steps on it:

| Pipeline step | What the harness runs |
|---|---|
| Validate inputs | The real `run:` script, extracted from `terraform-provision.yml` |
| Static checks | `pipeline/scripts/static-checks.sh` |
| Plan | A real `terraform plan` + `terraform show -json` of the reference module `terraform-aws-s3-bucket` |
| Policy check | `conftest test` with the real `policy/terraform`, `registry/catalog.json` and run data, same namespaces as CI |
| Module release | `pipeline/scripts/module-contract.sh` with a release tag |

What differs from a real pipeline run:

- **No cloud calls.** The AWS provider uses fake credentials, and `-refresh=false` is set. Nothing is created and nothing is read from AWS.
- **Module source.** The module is installed from a local folder because the private registry does not exist yet. After `show -json`, the harness writes the registry source and version into the plan, which is what a registry install records.
- **Tool versions.** conftest is 0.71.1 here; CI pins 0.56.0. Terraform is 1.17.2 here; the workflow pins 1.9.8.
- **E2E-22 checks configuration only.** It reads the apply job's `if:` condition and `environment:` gate. It does not push a branch and watch GitHub skip the job.
- **E2E-01 covers the plan stage only.** Apply and the real bucket need AWS.

## Results

| Case | Scenario | Expected | Result | Evidence |
|---|---|---|---|---|
| E2E-01 | Approved module, AWS (plan stage) | static checks + policy pass | **PASS** | `static exit 0; real plan of 6 resources; conftest exit 0: 11 tests, 11 passed, 0 warnings, 0 failures, 0 exceptions` |
| E2E-02 | Provenance tags (planned values) | all 6 tags with module, version, run URL | **PASS** | `{"cost-center": "cc-1234", "environment": "prod", "iod-module": "s3-bucket/aws", "iod-module-version": "1.5.0", "iod-pipeline-run": "https://github.com/acme/payments/actions/runs/42/attempts/1", "owner": "payments"}` |
| E2E-05 | Migrate raw resource (delete allowed) | policy allows the delete of the raw resource | **PASS** | `aws_s3_bucket.legacy ['delete']; conftest exit 0` |
| E2E-10 | Raw resource | static check fails | **PASS** | `exit 1: raw 'resource' blocks are not allowed; use an approved infraondemand module` |
| E2E-10b | Raw resource that gets past static checks | policy fails on the plan | **PASS** | `exit 1: terraform.iod.modules - aws_sqs_queue.raw: raw resources are not allowed; provision through an approved infraondemand module` |
| E2E-11 | Public module | static check fails | **PASS** | `exit 1: module source 'terraform-aws-modules/s3-bucket/aws' is not from app.terraform.io/infraondemand/` |
| E2E-12 | Forked git module | static check fails | **PASS** | `exit 1: module source 'git::https://github.com/me/fork.git' is not from app.terraform.io/infraondemand/` |
| E2E-13 | Unpinned version `~> 1.5` | policy fails | **PASS** | `exit 1: module.invoices_bucket: version must be pinned exactly (e.g. version = "1.5.0"), got '~> 1.5'` |
| E2E-14 | Blocked version `1.4.1` | policy fails | **PASS** | `exit 1: module.invoices_bucket: version 1.4.1 is blocked (known defect or vulnerability)` |
| E2E-15 | Module not in catalog | policy fails | **PASS** | `exit 1: module.invoices_bucket: 'experimental/aws' is not in the approved module catalog` |
| E2E-16 | Spoofed run tag (run 1, real run 42) | policy fails | **PASS** | `exit 1: module.invoices_bucket.aws_s3_bucket.this: iod-pipeline-run is '…/runs/1/attempts/1' but this run is '…/runs/42/attempts/1'` |
| E2E-17 | Backend override | static check fails | **PASS** | `exit 1: backend must be an empty block (e.g. backend "s3" {}); the pipeline supplies its configuration` |
| E2E-18 | Code execution: `data "external"` | static check fails | **PASS** | `exit 1: provisioners and the external data source are not allowed` |
| E2E-18b | Code execution: `local-exec` | static check fails | **PASS** | `exit 1: provisioners and the external data source are not allowed` |
| E2E-19 | Script injection: `environment = "dev; touch <file>"` | "Validate inputs" fails; nothing executes | **PASS** | `exit 1: environment must match [a-z0-9-]; marker file created: False; clean input exit 0` |
| E2E-22 | Feature branch apply (configuration) | apply only on main, not PRs, behind an environment | **PASS** | `apply if: github.ref == 'refs/heads/main' && github.event_name != 'pull_request'` |
| E2E-63 | Module tagged `v1.6.0` while code says `1.5.0` | module contract check fails | **PASS** | `v1.6.0 exit 1: release tag v1.6.0 does not match local.module_version 1.5.0; bump MODULE_VERSION before tagging; v1.5.0 exit 0` |

**Can the harness fail?** Yes. To check, I removed `1.4.1` from the blocked list in `catalog.json` and re-ran: E2E-14 failed (16/17), as it should. Then I restored the catalog.

## Not run: need real accounts (30 cases)

| Cases | Why they cannot run locally |
|---|---|
| E2E-03, 04 | Azure apply; opening the GitHub run from a real resource tag |
| E2E-20, 21, 23, 24, 25, 26 | GitHub OIDC tokens and AWS/Azure trust policies: need a GitHub org, an AWS account and an Azure tenant |
| E2E-30 to 42 | SCPs, permissions boundary, Azure RBAC and Policy: need an AWS Organization (management account) and an Azure management group |
| E2E-50 to 55 | EventBridge, Lambda, Security Hub, AWS Config, Log Analytics alerts: need deployed detection |
| E2E-60, 61, 62 | GitHub rulesets: need the `infraondemand` GitHub organisation |

The unit tests already cover the logic behind many of these (the SCP and boundary JSON, trust conditions, detector classification). What has not been checked is how AWS, Azure and GitHub actually behave when those policies are applied.
