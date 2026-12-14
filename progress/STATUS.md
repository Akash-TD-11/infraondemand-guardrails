# Status: done vs not done

Legend: ✅ done · 🟡 done in code, not yet proven in a real environment · ❌ not done

## Against the business requirement

| Requirement (from the epic) | How it is met | Status |
|---|---|---|
| Provision only through approved modules from the infraondemand private registry | Catalog + registry publishing; pipeline policy (Python validator) denies any other module source, uncatalogued modules and raw resources | 🟡 |
| Stop raw resources | Static check + pipeline policy (Python validator) (create/update denied, delete allowed for migration) | 🟡 |
| Stop public or forked modules | Static check + pipeline policy (Python validator) on module source | 🟡 |
| Stop local applies | Cloud roles trust only the approved workflow on `main`; state readable only by pipeline identities | 🟡 |
| Stop console-created resources | AWS SCP (only pipeline role may provision); Azure RBAC (people get Reader) | 🟡 |
| Security baseline enforced | Modules secure by default; module CI (contract, tests, tflint, checkov) gates releases | 🟡 |
| Tagging and cost controls | 6 required tags checked in policy, SCP, Azure Policy, AWS Config | 🟡 |
| Trace every resource to module, version, pipeline run | `iod-module`, `iod-module-version`, `iod-pipeline-run` tags, verified against the plan and the live run | 🟡 |
| Eliminate shadow infrastructure | Detection alerts on any non-pipeline write (AWS Lambda + Security Hub, Azure KQL alert) and flags untagged resources | 🟡 |

Everything is 🟡: built and unit-tested, but not deployed or end-to-end tested.

## By component

### Layer 1: Registry
- ✅ `registry/catalog.json`: approved modules, minimum and blocked versions (single source of truth)
- ✅ `registry/main.tf`: publishes catalog modules to the private registry; platform team manages modules
- ✅ `modules/terraform-aws-s3-bucket`: reference module showing the contract
- ✅ `.github/workflows/module-ci.yml` + `pipeline/scripts/module-contract.sh`: module quality gate
- ❌ Real approved modules (VPC, Azure storage, VNet) are listed in the catalog but not written

### Layer 2: Pipeline policy
- ✅ `.github/workflows/terraform-provision.yml`: the one approved pipeline (plan → policy → gated apply)
- ✅ `policy/terraform/*.rego`: module and tag policies (27 tests)
- ✅ `pipeline/scripts/static-checks.sh`, `init.sh`: pre-plan checks, platform-owned backend
- ✅ Input validation against script injection; Actions pinned to SHAs; no third-party policy binary in the pipeline
- ❌ Never run against a real team repo

### Layer 3: Cloud guardrails
- ✅ `guardrails/github`: OIDC subject template, platform repo ruleset, module tag and branch rulesets
- ✅ `guardrails/aws/org-scps`: deny provisioning outside pipeline, require tags, protect `iod-*` tags, tag policy
- ✅ `guardrails/aws/pipeline-roles`: plan and apply roles, permissions boundary, locked state bucket
- ✅ `guardrails/azure`: per-team identities and federated credentials, RBAC, tag policy (Deny), keyless state
- ❌ Not applied to any AWS org, Azure tenant or GitHub org

### Layer 4: Detection
- ✅ `detection/aws/member` + `central`: event forwarding, shadow-change Lambda, SNS, Security Hub, Config rule
- ✅ `detection/azure`: Activity Log to workspace, KQL alert on non-pipeline writes
- ❌ Alert routing (who is paged, runbook) not defined

### Testing and CI
- ✅ 101 automated tests, all passing locally and in GitHub CI
- ✅ `TEST_CASES.md`: 45 end-to-end sandbox cases with steps and expected results
- ✅ Repo CI (`ci.yml`) runs `make test` on every push and PR
- ✅ All Actions on Node 24 releases; Dependabot groups updates weekly
- 🟡 Dependabot Terraform updates fixed on branch `chore/dependabot-terraform-fix` (one-line provider blocks it could not edit); not yet merged
- ❌ tflint and checkov have never run (only in module repos' CI)
- 🟡 15 of 45 end-to-end cases run locally, all pass ([E2E_RESULTS.md](E2E_RESULTS.md)): real plan + Python policy validator, no cloud. The 30 that need AWS, Azure or GitHub org accounts are not run

## Not done (needed before production)

1. Replace placeholders: GitHub org `infraondemand`, registry host, Azure tenant ID, state account names
2. Build a sandbox (AWS OU + account, Azure subscription, test repo) and run the 30 E2E cases that need real accounts (and repeat E2E-01 and 22 for real)
3. Security and cloud platform team review of SCPs, permissions boundary and plan-role denies
4. Write the real approved modules and publish them
5. Define break-glass procedure, policy exception process, alert runbook and drift detection
6. Roll out: detection in audit mode 2–4 weeks → migrate teams → SCPs on pilot OU → all OUs → Azure Policy Deny → remove human write access
