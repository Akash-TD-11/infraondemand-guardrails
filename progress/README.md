# Progress: what has actually been done

Status as of **11 Dec 2026**: all four enforcement layers are built and tested in code. 101 of 101 automated tests pass locally and in GitHub CI. Nothing has been deployed to a real AWS, Azure or GitHub organisation yet.

| File | What it records |
|------|-----------------|
| [STATUS.md](STATUS.md) | Done vs not done, per layer and per requirement |
| [CHANGELOG.md](CHANGELOG.md) | Dated log of every piece of work, commit and PR |
| [TEST_RESULTS.md](TEST_RESULTS.md) | Latest test run: suites, counts, regression check, CI runs |

## The requirement

> Business teams must provision AWS and Azure infrastructure only through platform-approved Terraform modules from the infraondemand private registry. … This epic adds layered enforcement: registry, pipeline policy, cloud guardrails and detection.

## Done in one view

| Layer | Built | Unit-tested | Deployed to real cloud |
|-------|-------|-------------|------------------------|
| 1. Registry | ✅ | ✅ | ❌ |
| 2. Pipeline policy | ✅ | ✅ | ❌ |
| 3. Cloud guardrails (AWS, Azure, GitHub) | ✅ | ✅ | ❌ |
| 4. Detection (AWS, Azure) | ✅ | ✅ | ❌ |
| Hardening (escalation, data leaks, supply chain) | ✅ | ✅ | ❌ |
| Test suites + E2E test-case catalog | ✅ | n/a | E2E not run |

## Size of the work

- 3 commits on `main`, 1 merged PR (#6), 5 Dependabot PRs closed as superseded
- 41 tracked files, about 3,500 lines of Terraform, Rego, Python, shell and workflow YAML
- 101 automated test cases across 12 suites, plus 45 documented end-to-end sandbox cases

Repository: https://github.com/Akash-TD-11/infraondemand-guardrails
