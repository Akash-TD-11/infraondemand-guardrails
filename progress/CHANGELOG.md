# Changelog

Work on 11–15 Dec 2026 (IST). Newest first. Times come from commits and test logs; `—` means the time was not recorded.

| Time | Change | Where |
|------|--------|-------|
| 15 Dec | Moved from GitHub Actions to Bitbucket Cloud + HCP Terraform: added `guardrails/hcp` (workspaces, team access, dynamic credentials, Terraform Policy sets) and `guardrails/bitbucket` (repo restrictions via REST API); AWS/Azure trust switched to HCP workload identity by run phase, state buckets removed; run-tag policy now checks the running workspace; Bitbucket pipelines replace `.github/`; `init.sh` removed. `make test` 131/131, `make tfpolicy-test` 23/23, `make e2e-local` 16/16. Not yet run in Bitbucket or HCP | branch `feat/bitbucket-hcp` (not merged) |
| 14 Dec | Team dropped OPA. Replaced `policy/terraform/*.rego` with a Python validator (`policy/python-validator/`, runs in the pipeline, 35 tests) and HashiCorp Terraform Policy files for HCP Terraform (`policy/terraform-policy/`, catalog-sync test). Workflow, CI, Makefile and E2E runner switched off conftest/opa. `make test` and `make e2e-local` (17/17) pass. Ran `tfpolicy` 0.5.0: fixed functions it lacks (`lookup`, `coalesce`), non-short-circuit `||`, `meta.type` (resources only have `module_path`/`operation`); split policies and tests into setup/plan stages; 21/21 pass; mutation check (unblock 1.4.1, drop run-tag check, allow raw) caught by the matching test each time. Added CI job `tfpolicy` | branch `feat/replace-opa` (not merged) |
| 13 Dec | Ran the 15 E2E cases that need no cloud (real `terraform plan` + conftest, pipeline scripts, workflow input validation): 17/17 pass. Mutation check: unblocking 1.4.1 made E2E-14 fail. Added `tests/e2e_local/run_e2e.py`, `make e2e-local`, `progress/E2E_RESULTS.md` | branch `chore/dependabot-terraform-fix` (not merged) |
| — | Fixed Dependabot Terraform updates: rewrote one-line provider entries in 9 files, which Dependabot could not edit (`Content didn't change!` on azurerm). All tests re-run and passing | branch `chore/dependabot-terraform-fix` (not merged) |
| — | Added this `progress/` folder | branch `chore/dependabot-terraform-fix` (not merged) |
| 22:33 | Upgraded all 7 pinned Actions to Node 24 releases (checkout v7.0.1, setup-terraform v4.0.1, configure-aws-credentials v6.3.2, azure/login v3.1.0, upload-artifact v7.0.2, download-artifact v8.0.2, setup-tflint v6.3.2); grouped Dependabot updates. CI passed on PR and on `main` | PR #6, commit `8031de3` |
| 22:33 | Closed Dependabot PRs #1–#5 as superseded by #6 | GitHub |
| 21:20 | Added test suites: Terraform tests for 8 modules (mocked providers), Python tests for 3 scripts, Lambda handler tests, 13 more policy cases; `TEST_CASES.md` with 45 E2E cases. CI passed | commit `96938ba` |
| 21:14 | Full suite run including OPA: 101/101 pass; test report written | local + Claude Docs report |
| — | Mutation check: broke 3 controls on purpose; each was caught by a failing test | local |
| 20:54 | Created public repo and pushed first commit (needed a fresh `gh` login with `workflow` scope) | commit `3737feb` |
| Before push | Hardening: bounded apply role (no IAMFullAccess, permissions boundary), plan role denied data reads, Actions pinned to SHAs, conftest SHA-256 check, `persist-credentials: false`, input validation, GitHub rulesets + CODEOWNERS, module CI + contract script + contract tests, Dependabot | commit `3737feb` |
| Before push | Initial build of all four layers: registry, pipeline workflow + OPA policies, AWS/Azure/GitHub guardrails, AWS/Azure detection, reference module, example team repo | commit `3737feb` |

## Pull requests

| PR | Title | Outcome |
|----|-------|---------|
| #6 | Upgrade all pinned Actions to Node 24 releases | Merged (squash) |
| #5 | Bump aws-actions/configure-aws-credentials 4.3.1 → 6.3.2 | Closed, superseded by #6 |
| #4 | Bump actions/checkout 4.4.0 → 7.0.1 | Closed, superseded by #6 |
| #3 | Bump hashicorp/setup-terraform 3.1.2 → 4.0.1 | Closed, superseded by #6 |
| #2 | Bump actions/download-artifact 4.3.0 → 8.0.2 | Closed, superseded by #6 |
| #1 | Bump actions/upload-artifact 4.6.2 → 7.0.2 | Closed, superseded by #6 |
