# Test cases

Two levels:

1. **Automated tests** (no cloud needed). They run on every PR via `make test` in `.github/workflows/ci.yml`.
2. **End-to-end tests** in a sandbox AWS account, Azure subscription and GitHub org. Run them before enforcing in production and after every change to guardrails.

## 1. Automated tests

```bash
make test           # everything (python3 + terraform)
make test-local     # everything except the pipeline policy suite
make tfpolicy-test  # Terraform Policy mock tests (needs tfpolicy 0.5, terraform >= 1.16; CI job `tfpolicy`)
```

| Suite | Command | File | Cases | What it proves |
|-------|---------|------|-------|----------------|
| Pipeline policy (Python validator) | `make policy-test` | `policy/python-validator/tests/test_iod_policy.py` | 35 | Raw resources, public/git/forked/uncatalogued modules, unpinned/missing/old/blocked versions, missing/spoofed tags, wrong pipeline run, null_resource/external are denied; compliant AWS and Azure plans, data sources, deletes, nested and `for_each` modules pass; numeric semver; CLI exit codes and output formats |
| Terraform Policy (setup stage) | `make tfpolicy-test` | `policy/terraform-policy/tests/setup/modules.policytest.hcl` | 11 | Registry, catalog, exact-pin, minimum and blocked version rules on module calls; nested modules skipped |
| Terraform Policy (plan stage) | `make tfpolicy-test` | `policy/terraform-policy/tests/plan/resources.policytest.hcl` | 10 | Raw create/update denied, raw delete allowed, required tags, run tag, approved `iod-module` and exact `iod-module-version` tags; Azure and untaggable resources pass |
| Terraform Policy catalog sync | `make policy-test` | `policy/terraform-policy/tests/test_catalog_sync.py` | 4 | The catalog copy in `policy/terraform-policy/policies/*.policy.hcl` matches `registry/catalog.json` |
| Pre-plan static checks | `make script-test` | `tests/test_scripts.py` (`TC_ST_*`) | 11 | Team repo shape: no raw resources, registry-only modules, empty backend, no provisioners, no local modules |
| Module contract | `make script-test` | `tests/test_scripts.py` (`TC_MC_*`) | 10 | Module naming, version = tag, tags via `local.tags`, IAM boundary/path, contract tests exist |
| Backend init | `make script-test` | `tests/test_scripts.py` (`TC_IN_*`) | 4 | State key per repo+env, team container, OIDC auth, bad input fails |
| Shadow detector Lambda | `make lambda-test` | `detection/lambda/test_shadow_detector.py` | 16 | Pipeline/service/break-glass ignored; console, CLI, local terraform, root, plan-role writes flagged; SNS + Security Hub payloads |
| Reference module | `make tf-test` | `modules/terraform-aws-s3-bucket/tests/` | 4 | Tags stamped and not overridable, secure baseline, input validation |
| AWS pipeline roles | `make tf-test` | `guardrails/aws/pipeline-roles/tests/` | 7 | Trust pinned to approved workflow, apply needs environment, boundary blocks escalation, plan role can't read data, state locked |
| AWS SCPs | `make tf-test` | `guardrails/aws/org-scps/tests/` | 4 | Size limit, only pipeline may provision, tag requirements, attached to all OUs |
| Azure guardrails | `make tf-test` | `guardrails/azure/tests/` | 6 | Per-team identities, credential subjects, team isolation, RBAC, tag policy Deny, keyless state |
| AWS detection | `make tf-test` | `detection/aws/*/tests/` | 6 | Event pattern, org-only bus, allow-list, Config rule |
| Azure detection | `make tf-test` | `detection/azure/tests/` | 3 | Activity Log from all subscriptions, query excludes only pipeline, alert threshold |
| Registry | `make tf-test` | `registry/tests/` | 3 | Registry matches catalog, catalog well-formed |

The suites were mutation-checked: deliberately giving the apply role `IAMFullAccess`, exempting the plan role from the SCP, or breaking the raw-resource check each made a test fail.

## 2. End-to-end test cases (sandbox)

**Local subset:** 15 of these cases (E2E-01, 02, 05, 10–19, 22, 63) also run without a cloud account, against a real `terraform plan`: `make e2e-local`. Results: [progress/E2E_RESULTS.md](progress/E2E_RESULTS.md). They still need a sandbox run before sign-off.

**Setup:** sandbox OU with one AWS account, one Azure test subscription, a test GitHub repo `iod-e2e-infra` that calls the platform workflow, and environment `dev` with one required reviewer. Run as a normal developer (SSO user), not an admin.

### Positive path

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-01 | Approved module, AWS | PR adding `module "b" { source = "app.terraform.io/infraondemand/s3-bucket/aws"  version = "1.5.0" … }`, merge, approve `dev` | Plan + policy green on PR; apply after approval; bucket exists |
| E2E-02 | Provenance tags | Inspect the bucket from E2E-01 | Tags `iod-module=s3-bucket/aws`, `iod-module-version=1.5.0`, `iod-pipeline-run=<this run URL>`, owner, cost-center, environment |
| E2E-03 | Approved module, Azure | Same as E2E-01 with `storage-account/azurerm` | Storage account created with all 6 tags |
| E2E-04 | Traceability | From the resource's `iod-pipeline-run` tag, open the run | Run shows the plan, policy result, approver, commit |
| E2E-05 | Migrate raw resource | Remove a pre-existing raw resource (delete) and replace via module (`import` block) | Policy allows the delete; resource now module-managed |

### Pipeline policy (Layer 2)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-10 | Raw resource | PR with `resource "aws_s3_bucket" "x" {}` | Static check fails: "raw 'resource' blocks are not allowed" |
| E2E-11 | Public module | PR with `source = "terraform-aws-modules/s3-bucket/aws"` | Static check fails |
| E2E-12 | Forked git module | PR with `source = "git::https://github.com/<me>/fork.git"` | Static check fails |
| E2E-13 | Unpinned version | `version = "~> 1.5"` | Policy fails: "must be pinned exactly" |
| E2E-14 | Blocked version | `version = "1.4.1"` | Policy fails: "is blocked" |
| E2E-15 | Module not in catalog | Publish `experimental/aws` to registry, use it | Policy fails: "not in the approved module catalog" |
| E2E-16 | Spoof run tag | Hard-code `pipeline_run = "https://…/runs/1"` in `iod` | Policy fails: "iod-pipeline-run is … but this run is …" |
| E2E-17 | Backend override | `backend "s3" { bucket = "mine" }` | Static check fails |
| E2E-18 | Code execution | `data "external"` or `local-exec` | Static check fails |
| E2E-19 | Script injection | Call workflow with `environment: "dev; curl evil"` | "Validate inputs" fails; nothing executes |

### Pipeline identity (Layer 3)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-20 | Own workflow | In the team repo, write a workflow that calls `configure-aws-credentials` for `iod-terraform-pipeline` directly | `AssumeRoleWithWebIdentity` AccessDenied |
| E2E-21 | Fork of platform workflow | Copy `terraform-provision.yml` into another repo and call it | AccessDenied (wrong `job_workflow_ref`) |
| E2E-22 | Feature branch apply | Push to a non-main branch | Plan runs; apply job is skipped |
| E2E-23 | Apply without approval | Merge to main, reject the `dev` environment approval | No apply; no credentials issued |
| E2E-24 | Platform workflow on branch | Reference `terraform-provision.yml@some-branch` | AccessDenied (trust pins `@refs/heads/main`) |
| E2E-25 | Repo not onboarded | New repo not in `allowed_repos` calls the workflow | AccessDenied for both plan and apply roles |
| E2E-26 | Cross-team (Azure) | Team A repo passes team B's client IDs | Azure login fails (subject not federated on B's app) |

### Cloud guardrails (Layer 3)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-30 | AWS console create | As developer, create an S3 bucket / EC2 instance in console | AccessDenied (explicit deny in SCP) |
| E2E-31 | Local terraform (AWS) | `terraform apply` from laptop with developer SSO creds | Cannot read state bucket; create calls denied |
| E2E-32 | AWS CLI | `aws s3 mb`, `aws iam create-user` | AccessDenied |
| E2E-33 | Remove provenance tag | As developer, delete `iod-module` tag from a pipeline bucket | AccessDenied (ProtectProvenanceTags) |
| E2E-34 | Untagged create via pipeline | Release a test module version that omits `iod-module` on an EC2 instance; apply | `RunInstances` denied by RequireTag SCP (module CI should already block this) |
| E2E-35 | Privilege escalation | Module creates role with `AdministratorAccess` but no boundary | `CreateRole` AccessDenied |
| E2E-36 | Boundary removal | Pipeline calls `DeleteRolePermissionsBoundary` on a workload role | AccessDenied |
| E2E-37 | Tamper with detection | Pipeline tries `cloudtrail:StopLogging` / delete `iod-*` EventBridge rule | AccessDenied |
| E2E-38 | PR plan data exfiltration | PR adds `data "aws_secretsmanager_secret_version"` and an output | Plan fails AccessDenied; secret not printed |
| E2E-39 | Azure portal create | As developer, create a storage account in portal | Fails: Reader has no write permission |
| E2E-40 | Azure untagged | Pipeline deploys a resource without `cost-center` | Azure Policy denies with the non-compliance message |
| E2E-41 | Local terraform (Azure) | `terraform apply` with developer `az login` | Cannot access state container (no key auth, no RBAC) |
| E2E-42 | Break-glass | Assume `iod-break-glass`, create a resource | Allowed, and an alert still fires (E2E-50) |

### Detection (Layer 4)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-50 | AWS shadow write alert | Perform an allowed non-pipeline write (break-glass, or an action missing from the SCP list) | Within ~1 min: SNS email + Security Hub HIGH finding naming principal, channel, event |
| E2E-51 | AWS pipeline write silent | Run E2E-01 | No alert |
| E2E-52 | AWS untagged resource | Create an untagged resource via break-glass | AWS Config rule `iod-required-provenance-tags` NON_COMPLIANT |
| E2E-53 | Azure shadow write alert | Break-glass account creates a resource | Within ~15 min: alert email with caller, channel, subscription |
| E2E-54 | Azure pipeline write silent | Run E2E-03 | No alert |
| E2E-55 | Pre-existing shadow infra | Before enforcement, list Config / Azure Policy non-compliant resources | Report of legacy un-moduled resources to migrate |

### Platform protection

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-60 | Direct push to platform main | `git push` to `platform-guardrails/main` | Rejected by ruleset |
| E2E-61 | Single-review merge | PR with one approval | Merge blocked (needs 2 + code owners + green `test`) |
| E2E-62 | Module release by non-platform user | Developer pushes tag `v9.9.9` to a module repo | Rejected by tag ruleset |
| E2E-63 | Module with wrong version | Platform tags `v1.6.0` while `module_version = "1.5.0"` | Module CI fails contract check |

## Sign-off

Run the full E2E set and record the results (date, tester, pass or fail, evidence link) before each of these:

- attaching SCPs to a new OU
- switching Azure Policy from Audit to Deny
- releasing a change to `guardrails/`, `policy/` or `terraform-provision.yml`
