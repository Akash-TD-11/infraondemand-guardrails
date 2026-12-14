# infraondemand guardrails

Business teams provision AWS and Azure only through approved Terraform modules
from the infraondemand private registry, via one pipeline. Enforcement is
layered, so bypassing one layer is caught by the next.

| # | Layer | What it stops | Where |
|---|-------|---------------|-------|
| 1 | **Registry** | Unvetted modules. Only the platform team can publish. `catalog.json` lists approved modules, minimum versions and blocked versions. | `registry/` |
| 2 | **Pipeline policy** | Raw resources, public/forked/git/local modules, unpinned or blocked versions, missing or spoofed provenance tags, `local-exec`/`external`. | `.github/workflows/terraform-provision.yml`, `policy/python-validator/`, `policy/terraform-policy/`, `pipeline/scripts/` |
| 3 | **Cloud guardrails** | Console clicks, local `terraform apply`, CLI changes. Only the pipeline identity can write, and it can only be obtained from the approved workflow file on `main`. State is reachable only by pipeline identities. | `guardrails/aws`, `guardrails/azure`, `guardrails/github` |
| 4 | **Detection** | Anything that gets through: break-glass use, gaps in the SCP action list, resources that predate the epic. | `detection/` |

## Pipeline policy (Layer 2)

The team dropped OPA/conftest. The plan-time rules now live in two folders:

| Folder | Engine | Runs where | Status |
|--------|--------|------------|--------|
| `policy/python-validator/` | `iod_policy.py`, Python standard library only | The GitHub Actions pipeline, on `terraform show -json tfplan`. **This is the enforcing check.** | All rules, 35 tests |
| `policy/terraform-policy/` | HashiCorp Terraform Policy (`*.policy.hcl`, `tfpolicy` 0.5.0) | HCP Terraform policy sets (Terraform >= 1.16). `policies/setup/` (module rules) runs before `init` downloads anything; `policies/plan/` (resource rules) runs on the plan. | Same rules, with the gaps below; 21 mock tests (`make tfpolicy-test`, CI job `tfpolicy`) |

Both read the approved-module list from `registry/catalog.json`. Terraform Policy can't read files, so its policies hold a copy of the list, and `policy/terraform-policy/tests/test_catalog_sync.py` fails CI if that copy drifts.

Gaps in the Terraform Policy version, all covered by the Python validator and `pipeline/scripts/static-checks.sh`:
- A resource policy sees only `meta.module_path` and `meta.operation`, not the module call that created the resource or the resource address. It checks that `iod-module` is an approved key and `iod-module-version` is an exact version, but not that they match the call.
- The `external` data source and provisioners aren't visible to resource policies.
- `iod-pipeline-run` is checked only when the `pipeline_run` input is set.

## How traceability works

Every taggable resource carries:

| Tag | Set by | Verified by |
|-----|--------|-------------|
| `iod-module`, `iod-module-version` | the module itself (hard-coded per release) | Policy: must equal the module call's source and pinned version |
| `iod-pipeline-run` | pipeline → `TF_VAR_iod_pipeline_run` → module | Policy: must equal the current run URL |
| `owner`, `cost-center`, `environment` | team, via the module's `iod` input | Policy + SCP / Azure Policy (deny) + Config / Policy (audit) |

Only the pipeline can change `iod-*` tags in AWS (SCP `ProtectProvenanceTags`).

## How "pipeline only" is enforced

1. `guardrails/github`: the org OIDC subject includes `job_workflow_ref`.
2. AWS roles and Azure federated credentials trust only
   `infraondemand/platform-guardrails/.github/workflows/terraform-provision.yml@refs/heads/main`.
   - `iod-terraform-plan`: read-only, any branch or PR.
   - `iod-terraform-pipeline`: write, only from a GitHub **environment**, whose
     required reviewers gate apply.
3. AWS SCP `iod-deny-provisioning-outside-pipeline` denies create/modify actions
   to every principal except the pipeline role, break-glass and AWS service roles.
   Azure: humans get `Reader`, and only the team's apply identity gets `Contributor`.
4. The state bucket or container denies everyone but the pipeline identities.

## Hardening built in

| Risk | Control | Where |
|------|---------|-------|
| Pipeline creates an admin role and escalates | Apply role = `PowerUserAccess` (no IAM) + IAM only under `/iod-workload/`, and every new role must carry the `iod-workload-boundary` permissions boundary, which also stops the pipeline from editing platform identities, audit or detection | `guardrails/aws/pipeline-roles` |
| PR plan reads secrets or data and prints it | Plan role: `ReadOnlyAccess` with explicit denies on object reads, KMS decrypt, Secrets Manager, DynamoDB items, logs, etc. | `guardrails/aws/pipeline-roles` |
| Compromised third-party Action or tool | All Actions pinned to commit SHAs; the plan policy is in-repo Python with no third-party packages; git credentials not persisted | `.github/workflows/*` |
| Script injection through workflow inputs | Inputs passed via env and validated against strict patterns | `terraform-provision.yml` |
| Someone changes the platform repo | 2 reviews + code owners + green CI on `main` | `guardrails/github`, `.github/CODEOWNERS` |
| A bad module version gets published | Release tags only by the platform team; module CI = contract check, `terraform test`, tflint, checkov | `module-ci.yml`, `pipeline/scripts/module-contract.sh` |

### Module contract (checked in module CI)

- Repo `terraform-<provider>-<name>`, `local.module_name = "<name>/<provider>"`, `local.module_version` = release tag
- `variable "iod"`, and every resource's `tags` built from `local.tags` (iod-* tags cannot be overridden by callers)
- IAM roles: `path = "/iod-workload/"`, `permissions_boundary = <workload_boundary_arn output>`
- No provisioners or `external` data source
- `tests/*.tftest.hcl` contract tests (mocked provider), as in `modules/terraform-aws-s3-bucket/tests`

## Rollout order

1. `registry/`: publish the approved modules (refactor them to the contract in `modules/terraform-aws-s3-bucket`).
2. `guardrails/github`, then `guardrails/aws/pipeline-roles` (per account, through StackSets) and `guardrails/azure`.
3. `detection/`: start in **audit only** and watch for 2–4 weeks to find shadow infra and missing SCP actions.
4. Migrate teams: replace raw resources with modules (`moved`/`import` blocks; deletes of raw resources are allowed by policy).
5. Turn on enforcement: attach the SCPs to one pilot OU, then to all OUs. Azure Policy `effect = Deny`.
6. Remove humans' write roles in AWS (SSO permission sets) and Azure.

## Tests

```bash
make test           # all automated suites (python3 + terraform)
make test-local     # all except the pipeline policy suite
make tfpolicy-test  # Terraform Policy suite (needs tfpolicy 0.5, terraform >= 1.16; TFPOLICY=<path> to override)
```

134 automated cases across 15 suites (21 of them in `make tfpolicy-test`), plus 45 end-to-end sandbox cases. See [TEST_CASES.md](TEST_CASES.md).

## Placeholders to replace

- GitHub org `infraondemand`, registry host `app.terraform.io/infraondemand/`
- `AZURE_TENANT_ID`, state account names in the workflow `env:` block
- `examples/team-app`: account ID, team values

## Known limits

- The SCP action list is an allowlist of *dangerous* actions, not every write. Detection covers the rest; extend `provisioning_actions` as services are onboarded.
- Azure Policy cannot check who the caller is, so RBAC is the Azure equivalent of the SCP.
- The Azure tag policy uses `mode = Indexed`, so resource groups are not covered. Add a second definition if teams create resource groups.
- The plan role's data-read denies break refresh for a few resource types (`aws_s3_object`, `aws_secretsmanager_secret_version`, SecureString `aws_ssm_parameter`). Modules should not manage secret values; manage those outside Terraform or with `ignore_changes`.
- Pinned Actions and tool versions need updating. Dependabot proposes them weekly as one grouped PR. Major Action bumps are checked by repo CI only for `checkout` and `setup-terraform`; re-run E2E-01 after merging one.
- Org rulesets need GitHub Team or Enterprise.
