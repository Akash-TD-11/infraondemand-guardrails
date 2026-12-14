# Test results

Latest run: **14 Dec 2026** (previous: 11 Dec 2026, after the provider-block reformat). **101 / 101 pass, 0 fail.** Tools: Terraform 1.17.2, OPA 1.23.2, Python 3.13.12. All cloud providers mocked; no credentials used.

| Suite | Cases | Result |
|-------|-------|--------|
| Pipeline policy (OPA) | 27 | ✅ 27/27 |
| Shadow detector Lambda | 16 | ✅ 16/16 |
| Pre-plan static checks | 11 | ✅ 11/11 |
| Module contract script | 10 | ✅ 10/10 |
| AWS pipeline roles | 7 | ✅ 7/7 |
| Azure guardrails | 6 | ✅ 6/6 |
| Backend init script | 4 | ✅ 4/4 |
| AWS org SCPs | 4 | ✅ 4/4 |
| AWS central detection | 4 | ✅ 4/4 |
| Reference S3 module | 4 | ✅ 4/4 |
| Azure detection | 3 | ✅ 3/3 |
| Registry and catalog | 3 | ✅ 3/3 |
| AWS member detection | 2 | ✅ 2/2 |
| **Total** | **101** | **✅ 101/101** |

Also passing: `terraform validate` on 9 folders, `terraform fmt -check`, module contract on the reference module, static checks on the example team repo.

## Regression check

| Deliberate break | Caught by |
|---|---|
| Apply role given `IAMFullAccess` | `apply_role_is_bounded` |
| Plan role exempted from the provisioning SCP | `only_pipeline_may_provision` |
| Raw-resource check disabled | `TC_ST_02_raw_resource_rejected` |

## GitHub CI runs

| Run | Trigger | Result |
|-----|---------|--------|
| [48818051675](https://github.com/Akash-TD-11/infraondemand-guardrails/actions/runs/48818051675) | push `96938ba` (tests added) | ✅ pass, Node 20 warning |
| [48831633369](https://github.com/Akash-TD-11/infraondemand-guardrails/actions/runs/48831633369) | PR #6 | ✅ pass, no warnings |
| [48831965875](https://github.com/Akash-TD-11/infraondemand-guardrails/actions/runs/48831965875) | push `8031de3` (merge of #6) | ✅ pass |
| 48831974208 | Dependabot Terraform update | ❌ failed (`Content didn't change!`), fixed on `chore/dependabot-terraform-fix` |

## Not yet run

- End-to-end cases (`TEST_CASES.md`): 15 of 45 run locally (13 Dec, re-run 14 Dec), 17/17 checks pass; see [E2E_RESULTS.md](E2E_RESULTS.md). 30 need real cloud accounts
- tflint and checkov: run only in module repos' CI, which does not exist yet

How to re-run: `brew install opa && make test`.
