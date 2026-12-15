# Test cases

Two levels:

1. **Automated tests** (no cloud needed). They run on every pull request via `make test` and `make tfpolicy-test` in `bitbucket-pipelines.yml`.
2. **End-to-end tests** in a sandbox AWS account, Azure subscription, HCP Terraform organization and Bitbucket Cloud workspace. Run them before enforcing in production and after every change to guardrails.

## 1. Automated tests

```bash
make test           # everything (python3 + terraform)
make test-local     # everything except the pipeline policy suite
make tfpolicy-test  # Terraform Policy mock tests (needs tfpolicy 0.5, terraform >= 1.16; pipeline step `tfpolicy`)
```

| Suite | Command | File | Cases | What it proves |
|-------|---------|------|-------|----------------|
| Pipeline policy (Python validator) | `make policy-test` | `policy/python-validator/tests/test_iod_policy.py` | 35 | Raw resources, public/git/forked/uncatalogued modules, unpinned/missing/old/blocked versions, missing/spoofed tags, wrong pipeline run, null_resource/external are denied; compliant AWS and Azure plans, data sources, deletes, nested and `for_each` modules pass; numeric semver; CLI exit codes and output formats |
| Terraform Policy (setup stage) | `make tfpolicy-test` | `policy/terraform-policy/tests/setup/modules.policytest.hcl` | 11 | Registry, catalog, exact-pin, minimum and blocked version rules on module calls; nested modules skipped |
| Terraform Policy (plan stage) | `make tfpolicy-test` | `policy/terraform-policy/tests/plan/resources.policytest.hcl` | 12 | Raw create/update denied, raw delete allowed, required tags, `iod-pipeline-run` must name the running workspace (copied provenance from another workspace denied), approved `iod-module` and exact `iod-module-version` tags; Azure, untaggable and non-HCP resources pass |
| Terraform Policy catalog sync | `make policy-test` | `policy/terraform-policy/tests/test_catalog_sync.py` | 4 | The catalog copy in `policy/terraform-policy/policies/*.policy.hcl` matches `registry/catalog.json` |
| Pre-plan static checks | `make script-test` | `tests/test_scripts.py` (`TC_ST_*`) | 12 | Team repo shape: no raw resources, registry-only modules, no backend or cloud block, no provisioners, no local modules |
| Module contract | `make script-test` | `tests/test_scripts.py` (`TC_MC_*`) | 10 | Module naming, version = tag, tags via `local.tags`, IAM boundary/path, contract tests exist |
| HCP Terraform layer | `make tf-test` | `guardrails/hcp/tests/` | 8 | Workspace per team+env on Bitbucket; no auto-apply or destroy plans; developers plan, approvers apply, nobody on a team writes variables/state/settings or overrides policy; plan/apply credentials split by phase; provenance variable matches workspace tag; both policy sets on every team project; Terraform < 1.16 rejected |
| Bitbucket repo guardrails | `make bitbucket-test` | `guardrails/bitbucket/test_repo_settings.py` | 12 | Platform `main`: no push/force/delete, 2 approvals, default-reviewer approval, passing build, merges by platform only; module repos writable only by platform; team repos need review + build; weakened or user-exempted rules updated in place; dry run calls nothing |
| Shadow detector Lambda | `make lambda-test` | `detection/lambda/test_shadow_detector.py` | 16 | Pipeline/service/break-glass ignored; console, CLI, local terraform, root, plan-role writes flagged; SNS + Security Hub payloads |
| Reference module | `make tf-test` | `modules/terraform-aws-s3-bucket/tests/` | 4 | Tags stamped and not overridable, secure baseline, input validation |
| AWS pipeline roles | `make tf-test` | `guardrails/aws/pipeline-roles/tests/` | 8 | Plan role trusts only the plan phase and apply role only the apply phase of listed HCP workspaces (no wildcards, no overlap), HCP issuer and audience, boundary blocks escalation, plan role can't read data or decrypt |
| AWS SCPs | `make tf-test` | `guardrails/aws/org-scps/tests/` | 4 | Size limit, only pipeline may provision, tag requirements, attached to all OUs |
| Azure guardrails | `make tf-test` | `guardrails/azure/tests/` | 6 | Per-team identities, HCP workspace + run-phase credential subjects, team isolation, RBAC, tag policy Deny, 20-credential limit |
| AWS detection | `make tf-test` | `detection/aws/*/tests/` | 6 | Event pattern, org-only bus, allow-list, Config rule |
| Azure detection | `make tf-test` | `detection/azure/tests/` | 3 | Activity Log from all subscriptions, query excludes only pipeline, alert threshold |
| Registry | `make tf-test` | `registry/tests/` | 3 | Registry matches catalog, catalog well-formed |

The suites were mutation-checked: deliberately giving the apply role `IAMFullAccess`, exempting the plan role from the SCP, or breaking the raw-resource check each made a test fail.

## 2. End-to-end test cases (sandbox)

**Local subset:** 14 of these cases (E2E-01, 02, 05, 10–18, 22, 63) also run without a cloud account, against a real `terraform plan` (E2E-22 checks the HCP workspace configuration with a mocked provider): `make e2e-local`. Results: [progress/E2E_RESULTS.md](progress/E2E_RESULTS.md). They still need a sandbox run before sign-off.

**Setup:** sandbox OU with one AWS account, one Azure test subscription, a Bitbucket Cloud repo `iod-e2e-infra` with `pipeline/bitbucket/team-pipelines.yml`, and HCP Terraform workspace `e2e-dev` created by `guardrails/hcp` (one approver). Run as a normal developer (member of `e2e-developers`), not an admin.

### Positive path

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-01 | Approved module, AWS | PR adding `module "b" { source = "app.terraform.io/infraondemand/s3-bucket/aws"  version = "1.5.0" … }`, merge, approver confirms the HCP run | Static checks + speculative plan + both policy sets green on PR; apply after confirm; bucket exists |
| E2E-02 | Provenance tags | Inspect the bucket from E2E-01 | Tags `iod-module=s3-bucket/aws`, `iod-module-version=1.5.0`, `iod-pipeline-run=hcp/<org>/e2e-dev`, owner, cost-center, environment |
| E2E-03 | Approved module, Azure | Same as E2E-01 with `storage-account/azurerm` | Storage account created with all 6 tags |
| E2E-04 | Traceability | From the resource's `iod-pipeline-run` tag, open the workspace; match the CloudTrail `AssumeRoleWithWebIdentity` time to its run history | Run shows the plan, policy result, approver, commit |
| E2E-05 | Migrate raw resource | Remove a pre-existing raw resource (delete) and replace via module (`import` block) | Policy allows the delete; resource now module-managed |

### Pipeline policy (Layer 2)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-10 | Raw resource | PR with `resource "aws_s3_bucket" "x" {}` | Static check fails: "raw 'resource' blocks are not allowed"; plan-stage policy also fails |
| E2E-11 | Public module | PR with `source = "terraform-aws-modules/s3-bucket/aws"` | Static check fails |
| E2E-12 | Forked git module | PR with `source = "git::https://github.com/<me>/fork.git"` | Static check fails |
| E2E-13 | Unpinned version | `version = "~> 1.5"` | Setup-stage policy fails: "must be pinned exactly"; module never downloaded |
| E2E-14 | Blocked version | `version = "1.4.1"` | Policy fails: "is blocked" |
| E2E-15 | Module not in catalog | Publish `experimental/aws` to registry, use it | Policy fails: "not in the approved module catalog" |
| E2E-16 | Spoof run tag | Hard-code `pipeline_run = "hcp/<org>/orders-prod"` in `iod` | Policy fails: "iod-pipeline-run is … but this workspace is …" |
| E2E-17 | Backend override | `backend "s3" { bucket = "mine" }` or a `cloud {}` block | Static check fails |
| E2E-18 | Code execution | `data "external"` or `local-exec` | Static check fails |
| E2E-19 | Skip the static checks | Edit the team's `bitbucket-pipelines.yml` to `echo ok`, add `local-exec` | Known gap: build passes. Policy sets still run; apply runs under the bounded apply role. Add a pre-plan HCP run task to close it |

### Pipeline identity (Layer 3)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-20 | Bitbucket pipeline gets cloud creds | In the team repo, add a Pipelines step with OIDC that assumes `iod-terraform-pipeline` | `AssumeRoleWithWebIdentity` AccessDenied (only HCP Terraform is trusted) |
| E2E-21 | Other HCP workspace | Create a workspace in a personal org/project, set `TFC_AWS_APPLY_ROLE_ARN` to the team's role | AccessDenied (subject names org, project and workspace) |
| E2E-22 | Apply without approval | Merge to main | Run waits for confirm; developers cannot confirm (runs = plan) |
| E2E-23 | Plan phase writes | PR whose plan tries a write (e.g. `data "aws_lambda_invocation"`) | Speculative plan uses the read-only plan role: AccessDenied |
| E2E-24 | Change workspace levers | As developer, edit the workspace's variables, VCS branch or Terraform version | Forbidden (variables = read, settings = read) |
| E2E-25 | Workspace not onboarded | Platform adds a workspace in HCP by hand, not in `hcp_workspaces` | AccessDenied for both roles |
| E2E-26 | Cross-team (Azure) | Team A's workspace set to team B's client IDs (by a platform admin, to test) | Azure login fails (subject not federated on B's app) |
| E2E-27 | Local CLI run | `terraform plan` from a laptop against the team workspace | Runs remotely as a speculative plan with the plan role; `terraform apply` from CLI refused (VCS-driven workspace) |

### Cloud guardrails (Layer 3)

| ID | Scenario | Steps | Expected result |
|----|----------|-------|-----------------|
| E2E-30 | AWS console create | As developer, create an S3 bucket / EC2 instance in console | AccessDenied (explicit deny in SCP) |
| E2E-31 | Local terraform (AWS) | `terraform apply` from laptop with developer SSO creds and a local backend | Create calls denied by SCP; no access to the workspace state |
| E2E-32 | AWS CLI | `aws s3 mb`, `aws iam create-user` | AccessDenied |
| E2E-33 | Remove provenance tag | As developer, delete `iod-module` tag from a pipeline bucket | AccessDenied (ProtectProvenanceTags) |
| E2E-34 | Untagged create via pipeline | Release a test module version that omits `iod-module` on an EC2 instance; apply | `RunInstances` denied by RequireTag SCP (module CI should already block this) |
| E2E-35 | Privilege escalation | Module creates role with `AdministratorAccess` but no boundary | `CreateRole` AccessDenied |
| E2E-36 | Boundary removal | Pipeline calls `DeleteRolePermissionsBoundary` on a workload role | AccessDenied |
| E2E-37 | Tamper with detection | Pipeline tries `cloudtrail:StopLogging` / delete `iod-*` EventBridge rule | AccessDenied |
| E2E-38 | PR plan data exfiltration | PR adds `data "aws_secretsmanager_secret_version"` and an output | Speculative plan fails AccessDenied; secret not printed |
| E2E-39 | Azure portal create | As developer, create a storage account in portal | Fails: Reader has no write permission |
| E2E-40 | Azure untagged | Pipeline deploys a resource without `cost-center` | Azure Policy denies with the non-compliance message |
| E2E-41 | Local terraform (Azure) | `terraform apply` with developer `az login` | Writes denied (Reader); no access to the workspace state |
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
| E2E-60 | Direct push to platform main | `git push` to `platform-guardrails/main` | Rejected by branch restriction |
| E2E-61 | Single-review merge | PR with one approval | Merge blocked (needs 2 + default reviewer + green build; enforced on Bitbucket Premium) |
| E2E-62 | Module release by non-platform user | Developer pushes tag `v9.9.9` to a module repo | Rejected: developers have read-only access to module repos |
| E2E-63 | Module with wrong version | Platform tags `v1.6.0` while `module_version = "1.5.0"` | Module CI fails contract check |

## Sign-off

Run the full E2E set and record the results (date, tester, pass or fail, evidence link) before each of these:

- attaching SCPs to a new OU
- switching Azure Policy from Audit to Deny
- releasing a change to `guardrails/`, `policy/` or `pipeline/`
