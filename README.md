# infraondemand guardrails

Business teams provision AWS and Azure only through approved Terraform modules
from the infraondemand private registry, and only through HCP Terraform
workspaces the platform team owns. Code lives in Bitbucket Cloud. Enforcement is
layered, so bypassing one layer is caught by the next.

| # | Layer | What it stops | Where |
|---|-------|---------------|-------|
| 1 | **Registry** | Unvetted modules. Only the platform team can publish. `catalog.json` lists approved modules, minimum versions and blocked versions. | `registry/` |
| 2 | **Pipeline policy** | Raw resources, public/forked/git/local modules, unpinned or blocked versions, missing or spoofed provenance tags, `local-exec`/`external`. | `policy/terraform-policy/` (HCP policy sets), `pipeline/scripts/static-checks.sh` (Bitbucket PR check), `policy/python-validator/` |
| 3 | **Cloud and platform guardrails** | Console clicks, local `terraform apply`, CLI changes, runs from anywhere but the team's HCP workspace. Only HCP Terraform runs of platform-owned workspaces get cloud credentials, read-only for plans, write only for confirmed applies. | `guardrails/hcp`, `guardrails/aws`, `guardrails/azure`, `guardrails/bitbucket` |
| 4 | **Detection** | Anything that gets through: break-glass use, gaps in the SCP action list, resources that predate the epic. HCP drift detection also flags out-of-band changes per workspace. | `detection/`, `guardrails/hcp` (`assessments_enabled`) |

## How a change reaches the cloud

1. A developer opens a pull request in the team's Bitbucket repo.
2. Bitbucket Pipelines runs `static-checks.sh` (`pipeline/bitbucket/team-pipelines.yml`); a passing build is a merge check.
3. HCP Terraform runs a speculative plan of the team's workspace with the **read-only plan role**. Both Terraform Policy sets run: module rules before `init` downloads anything, resource and tag rules on the plan.
4. On merge, HCP Terraform queues a run. A team **approver** confirms the apply, which runs with the **apply role**.

## Pipeline policy (Layer 2)

| Folder | Engine | Runs where |
|--------|--------|------------|
| `policy/terraform-policy/` | HashiCorp Terraform Policy (`*.policy.hcl`, `tfpolicy` 0.5.0) | **Enforcing.** Two HCP policy sets created by `guardrails/hcp`, attached to every team project. `policies/setup/` (module source and version) runs at the setup stage; `policies/plan/` (raw resources, tags, provenance) at the plan stage. 23 mock tests. |
| `pipeline/scripts/static-checks.sh` | bash | Team repos' Bitbucket PR pipeline. Catches what Terraform Policy cannot see: provisioners, the `external` data source, `backend`/`cloud` blocks, local modules. |
| `policy/python-validator/` | `iod_policy.py`, Python standard library only | Not wired into a pipeline. The same rules on any `terraform show -json` plan: for local checks, audits, or an HCP pre-apply run task later. 35 tests. |

Terraform Policy can't read files, so its policies hold a copy of the approved-module list from `registry/catalog.json`; `policy/terraform-policy/tests/test_catalog_sync.py` fails CI if the copy drifts.

Gaps in Terraform Policy, and what covers them:
- A resource policy sees only `meta.module_path`, `meta.operation` and the workspace's tags. It checks that `iod-module` is an approved key and `iod-module-version` an exact version, not that they match the module call. Modules hard-code these tags per release and callers cannot override them (module contract).
- Provisioners and the `external` data source are invisible to it. `static-checks.sh` catches them, but a team can edit its own `bitbucket-pipelines.yml`. To close this, run the static checks as an HCP **pre-plan run task**; until then the apply role's permissions boundary limits what such code could do.

## How traceability works

Every taggable resource carries:

| Tag | Set by | Verified by |
|-----|--------|-------------|
| `iod-module`, `iod-module-version` | the module itself (hard-coded per release) | Module contract; policy checks they are an approved key and an exact version |
| `iod-pipeline-run` | HCP workspace variable `iod_pipeline_run = hcp/<org>/<workspace>` → module | Plan-stage policy: must equal `hcp/<org>/<workspace tag iod-workspace>` of the workspace that is running |
| `owner`, `cost-center`, `environment` | team, via the module's `iod` input | Policy + SCP / Azure Policy (deny) + Config / Policy (audit) |

From a resource, the tag names the workspace; its run history shows the plan, policy results, approver and commit. CloudTrail's `AssumeRoleWithWebIdentity` events tie each AWS change to a run time. Only the pipeline can change `iod-*` tags in AWS (SCP `ProtectProvenanceTags`).

## How "HCP workspace only" is enforced

1. `guardrails/hcp` creates project `iod-<team>` and workspace `<team>-<env>` per environment, connected to the team's Bitbucket repo. `auto_apply` is off; destroy plans are off.
2. Team members are in `<team>-developers` (runs: plan) or `<team>-approvers` (runs: apply). Neither can write variables, state or settings, or override policy, so they cannot change the credentials, the branch, the Terraform version or the policy sets.
3. AWS roles (`guardrails/aws/pipeline-roles`) and Azure federated credentials (`guardrails/azure`) trust only HCP Terraform's workload identity tokens for those workspaces:
   - `iod-terraform-plan`: read-only, `sub = organization:<org>:project:iod-<team>:workspace:<ws>:run_phase:plan`
   - `iod-terraform-pipeline`: write, the same subject with `run_phase:apply`
   A Bitbucket pipeline, a laptop or any other HCP workspace cannot assume either.
4. AWS SCP `iod-deny-provisioning-outside-pipeline` denies create/modify actions to every principal except the pipeline role, break-glass and AWS service roles. Azure: humans get `Reader`, and only the team's apply identity gets `Contributor`.
5. State lives in HCP Terraform; teams can read outputs only.

## Hardening built in

| Risk | Control | Where |
|------|---------|-------|
| Pipeline creates an admin role and escalates | Apply role = `PowerUserAccess` (no IAM) + IAM only under `/iod-workload/`, and every new role must carry the `iod-workload-boundary` permissions boundary, which also stops the pipeline from editing platform identities, audit or detection | `guardrails/aws/pipeline-roles` |
| PR plan reads secrets or data and prints it | Speculative plans use the plan role: `ReadOnlyAccess` with explicit denies on object reads, KMS decrypt, Secrets Manager, DynamoDB items, logs, etc. | `guardrails/aws/pipeline-roles` |
| Team points its workspace at other credentials | Teams have `variables = read`; credentials are set by `guardrails/hcp`; cloud trust names the workspace | `guardrails/hcp` |
| Compromised tool in CI | Terraform and tfpolicy installed at pinned versions and checked against recorded SHA-256 sums; the Python tools use no third-party packages | `pipeline/bitbucket/install-tools.sh` |
| Someone changes the platform repo | `main`: no direct push, 2 approvals + default-reviewer approval + passing build, merges by `iod-platform` only, approvals reset on new commits | `guardrails/bitbucket` |
| A bad module version gets published | Only `iod-platform` can write to module repos (Bitbucket Cloud cannot protect tags); module pipeline = contract check, `terraform test`, tflint, checkov | `guardrails/bitbucket`, `pipeline/bitbucket/module-pipelines.yml` |

### Module contract (checked in the module pipeline)

- Repo `terraform-<provider>-<name>`, `local.module_name = "<name>/<provider>"`, `local.module_version` = release tag
- `variable "iod"`, and every resource's `tags` built from `local.tags` (iod-* tags cannot be overridden by callers)
- IAM roles: `path = "/iod-workload/"`, `permissions_boundary = <workload_boundary_arn output>`
- No provisioners or `external` data source
- `tests/*.tftest.hcl` contract tests (mocked provider), as in `modules/terraform-aws-s3-bucket/tests`

## Rollout order

1. HCP Terraform: connect the org to Bitbucket Cloud (Settings > Providers) and note the OAuth token ID. Confirm the org's plan includes policy enforcement and Terraform Policy.
2. `registry/`: publish the approved modules (refactor them to the contract in `modules/terraform-aws-s3-bucket`).
3. `guardrails/bitbucket`: `python3 -I guardrails/bitbucket/repo_settings.py --config guardrails/bitbucket/repo-settings.json` (dry run), then `--apply`.
4. `guardrails/hcp`: projects, workspaces, teams, policy sets. Its output `workload_identity_subjects` feeds the next step.
5. `guardrails/aws/pipeline-roles` (per account, through StackSets) and `guardrails/azure`; then set the Azure client IDs in `guardrails/hcp` and re-apply.
6. `detection/`: start in **audit only** and watch for 2–4 weeks to find shadow infra and missing SCP actions.
7. Migrate teams: add `pipeline/bitbucket/team-pipelines.yml`, remove `backend` blocks, replace raw resources with modules (`moved`/`import` blocks; deletes of raw resources are allowed by policy).
8. Turn on enforcement: attach the SCPs to one pilot OU, then to all OUs. Azure Policy `effect = Deny`.
9. Remove humans' write roles in AWS (SSO permission sets) and Azure.

## Tests

```bash
make test           # all automated suites (python3 + terraform)
make test-local     # all except the policy suites
make tfpolicy-test  # Terraform Policy suite (needs tfpolicy 0.5, terraform >= 1.16; TFPOLICY=<path> to override)
make e2e-local      # end-to-end cases that need no cloud account
```

154 automated cases across 16 suites (131 in `make test`, 23 in `make tfpolicy-test`), plus 46 end-to-end sandbox cases. `bitbucket-pipelines.yml` runs both on every pull request. See [TEST_CASES.md](TEST_CASES.md).

## Placeholders to replace

- Bitbucket workspace and HCP organization `infraondemand`, registry host `app.terraform.io/infraondemand/`
- `guardrails/hcp`: `bitbucket_oauth_token_id`, `teams`, `azure_tenant_id`
- `guardrails/bitbucket/repo-settings.json`: team repo slugs, default reviewers (account UUIDs)
- Secured workspace variable `IOD_PLATFORM_TOKEN` (repository access token for `platform-guardrails`, `repository:read`) for team and module pipelines
- `examples/team-app`: account ID, team values

## Known limits

- Terraform Policy is in beta in places and needs Terraform 1.16+ in every team workspace (`guardrails/hcp` rejects older versions). Check that your HCP Terraform plan includes policy enforcement.
- Static checks run in the team's own pipeline, which the team can edit (see the gaps above). The plan-stage policy and SCPs still apply.
- Bitbucket Cloud enforces merge checks only on the Premium plan; on Standard they are shown but can be bypassed.
- Bitbucket Cloud cannot protect tags, so module release control relies on write access to module repos.
- The SCP action list is an allowlist of *dangerous* actions, not every write. Detection covers the rest; extend `provisioning_actions` as services are onboarded.
- Azure Policy cannot check who the caller is, so RBAC is the Azure equivalent of the SCP. Each Azure app allows 20 federated credentials, so a team can have up to 20 workspaces.
- The Azure tag policy uses `mode = Indexed`, so resource groups are not covered. Add a second definition if teams create resource groups.
- The plan role's data-read denies break refresh for a few resource types (`aws_s3_object`, `aws_secretsmanager_secret_version`, SecureString `aws_ssm_parameter`). Modules should not manage secret values; manage those outside Terraform or with `ignore_changes`.
- Bitbucket has no Dependabot. Bump `install-tools.sh` versions and checksums, the tflint image and the checkov pin by hand, or add Renovate.
