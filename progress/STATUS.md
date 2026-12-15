# Status: done vs not done

Target platform: **Bitbucket Cloud + HCP Terraform** (moved from GitHub Actions on 15 Dec 2026).

Legend: ✅ done · 🟡 done in code, not yet proven in a real environment · ❌ not done

## Against the business requirement

| Requirement (from the epic) | How it is met | Status |
|---|---|---|
| Provision only through approved modules from the infraondemand private registry | Catalog + registry publishing; Terraform Policy sets in HCP deny any other module source, uncatalogued modules and raw resources | 🟡 |
| Stop raw resources | Static check + Terraform Policy (create/update denied, delete allowed for migration) | 🟡 |
| Stop public or forked modules | Static check + setup-stage Terraform Policy on module source (before download) | 🟡 |
| Stop local applies | Cloud roles trust only HCP Terraform runs of platform-owned workspaces (plan role for plans, apply role for confirmed applies); state lives in HCP | 🟡 |
| Stop console-created resources | AWS SCP (only pipeline role may provision); Azure RBAC (people get Reader) | 🟡 |
| Security baseline enforced | Modules secure by default; module pipeline (contract, tests, tflint, checkov) gates releases | 🟡 |
| Tagging and cost controls | 6 required tags checked in policy, SCP, Azure Policy, AWS Config | 🟡 |
| Trace every resource to module, version, pipeline run | `iod-module`, `iod-module-version`, `iod-pipeline-run` tags; `iod-pipeline-run` names the HCP workspace and policy checks it against the running workspace | 🟡 |
| Eliminate shadow infrastructure | Detection alerts on any non-pipeline write (AWS Lambda + Security Hub, Azure KQL alert) and flags untagged resources | 🟡 |

Everything is 🟡: built and unit-tested, but not deployed or end-to-end tested.

## By component

### Layer 1: Registry
- ✅ `registry/catalog.json`: approved modules, minimum and blocked versions (single source of truth)
- ✅ `registry/main.tf`: publishes catalog modules to the private registry; platform team manages modules
- ✅ `modules/terraform-aws-s3-bucket`: reference module showing the contract
- ✅ `pipeline/bitbucket/module-pipelines.yml` + `pipeline/scripts/module-contract.sh`: module quality gate
- ❌ Real approved modules (VPC, Azure storage, VNet) are listed in the catalog but not written

### Layer 2: Pipeline policy
- ✅ `guardrails/hcp`: one HCP Terraform workspace per team environment on Bitbucket; approver-confirmed applies; dynamic credentials per run phase; teams cannot edit variables, state or settings
- ✅ `policy/terraform-policy/`: Terraform Policy sets (setup + plan stage), enforcing in HCP (23 tests, mutation-checked)
- ✅ `policy/python-validator/`: same rules on a JSON plan (35 tests); not wired into a pipeline
- ✅ `pipeline/scripts/static-checks.sh` + `pipeline/bitbucket/team-pipelines.yml`: PR checks for provisioners, `external`, backends, local modules
- 🟡 Known gap: teams can edit their own Bitbucket pipeline to skip static checks; close with an HCP pre-plan run task
- ❌ Never run against a real team repo

### Layer 3: Cloud and platform guardrails
- ✅ `guardrails/bitbucket`: branch restrictions and group permissions for platform, module and team repos (REST API tool, dry run by default, 12 tests)
- ✅ `guardrails/aws/org-scps`: deny provisioning outside pipeline, require tags, protect `iod-*` tags, tag policy
- ✅ `guardrails/aws/pipeline-roles`: plan and apply roles trusting HCP workload identity by run phase, permissions boundary
- ✅ `guardrails/azure`: per-team identities federated to HCP workspaces by run phase, RBAC, tag policy (Deny)
- ❌ Not applied to any AWS org, Azure tenant, HCP Terraform org or Bitbucket workspace

### Layer 4: Detection
- ✅ `detection/aws/member` + `central`: event forwarding, shadow-change Lambda, SNS, Security Hub, Config rule
- ✅ `detection/azure`: Activity Log to workspace, KQL alert on non-pipeline writes
- ❌ Alert routing (who is paged, runbook) not defined

### Testing and CI
- ✅ 154 automated tests (131 `make test` + 23 `make tfpolicy-test`), all passing locally
- ✅ `TEST_CASES.md`: 46 end-to-end sandbox cases with steps and expected results
- 🟡 `bitbucket-pipelines.yml` runs both suites on every PR; not yet run in Bitbucket
- ❌ No Dependabot on Bitbucket: tool versions are bumped by hand (or add Renovate)
- ❌ tflint and checkov have never run (only in module repos' CI)
- 🟡 14 of 46 end-to-end cases run locally, 16/16 checks pass: real plan + Python policy validator and HCP workspace config, no cloud. The rest need AWS, Azure, HCP Terraform and Bitbucket accounts

## Not done (needed before production)

1. Replace placeholders: Bitbucket workspace and HCP org `infraondemand`, registry host, Bitbucket OAuth token ID, Azure tenant ID, team list, `IOD_PLATFORM_TOKEN`
2. Confirm the HCP Terraform plan includes policy enforcement and Terraform Policy; build a sandbox (AWS OU + account, Azure subscription, HCP org, Bitbucket repo) and run the E2E cases that need real accounts
3. Security and cloud platform team review of SCPs, permissions boundary and plan-role denies
4. Write the real approved modules and publish them
5. Define break-glass procedure, policy exception process, alert runbook and drift detection
6. Roll out: detection in audit mode 2–4 weeks → migrate teams → SCPs on pilot OU → all OUs → Azure Policy Deny → remove human write access
