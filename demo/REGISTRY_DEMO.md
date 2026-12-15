# Demo: Layer 1, Registry. One catalog, two policy engines

**Length:** about 10 minutes. **Message:** the platform team decides which modules and versions are allowed, in one file, and both policy engines enforce that decision the same way.

## Before the demo (5 minutes, once)

```bash
cd infraondemand-guardrails
brew tap hashicorp/tap && brew install hashicorp/tap/tfpolicy   # Terraform Policy CLI (0.5+)
make demo-registry                                              # dry run: should end with all ✓
```

- Make the terminal font large and the window wide (the lines are long).
- Have `registry/catalog.json` and `policy/terraform-policy/policies/setup/modules.policy.hcl` open in the editor in two tabs.
- No cloud account or network is needed during the demo; everything runs locally.
- Without `tfpolicy`, the Terraform Policy column shows `SKIPPED` and the rest still works.

## Run it live

```bash
make demo-registry PAUSE=1        # waits for Enter between scenarios
# or: python3 -I demo/registry_demo.py --pause [--only A,B,G] [--tfpolicy PATH]
```

## Talk track

### 1. The problem (1 min, no terminal)
"Today any team can use any Terraform module: something from the public registry, a fork on someone's laptop, an old version with a known bug. Layer 1 makes the platform team the only source of modules, and says exactly which versions are allowed."

### 2. The catalog (1 min, editor: `registry/catalog.json`)
- Four approved modules. Each has a **minimum version** (security baseline) and a list of **blocked versions** (known defects).
- `registry/main.tf` publishes exactly these to the private registry, and only the platform team can publish (`manage_modules`).
- "This one file is the decision. Everything you'll see next reads from it."

### 3. Two engines, same rules (30 s, the opening screen)
| | Python validator | Terraform Policy |
|---|---|---|
| Where | any plan JSON: laptop, audits, a future HCP run task | HCP Terraform policy set, on every team workspace |
| When | after `terraform plan` | **setup stage: before `terraform init` downloads the module** |
| Reads the catalog | directly from `catalog.json` | from a copy in `modules.policy.hcl`, kept in sync by CI |

"Terraform Policy is the one that blocks in production. The Python validator lets anyone check a plan without HCP, and proves the rules independently."

### 4. Scenarios (5 min, press Enter through them)
| | What the team wrote | Say |
|---|---|---|
| **A** | approved module, `1.5.0` | "The happy path. Both allow it." |
| **B** | `terraform-aws-modules/s3-bucket/aws` | "Popular and well made, but not ours: not reviewed, not tagged for cost and traceability. Denied." |
| **C** | `git::…/fork.git` | "A fork escapes every review. Denied. In HCP this happens before the code is even downloaded." |
| **D** | `infraondemand/experimental/aws` | "It's in our registry, but nobody approved it. Being published isn't enough; it must be in the catalog." |
| **E** | `~> 1.5` | "A range would silently pull a new release into production. We require an exact pin, so every resource maps to one known version." |
| **F** | `1.3.9` | "Older than the security baseline. Denied, with the minimum in the message." |
| **G** | `1.4.1` | "This release has a known defect. Blocked." |

Point at the summary table: **both engines agree on every scenario, and every message tells the team what to do.**

### 5. Act 2: block a version live (2 min)
"Suppose we find a defect in 1.5.0, the version teams use today."
1. One line in `catalog.json` adds `1.5.0` to `blocked_versions`.
2. The Python validator denies 1.5.0 straight away.
3. The catalog-sync test **fails**: the Terraform Policy copy is now out of date, so CI won't let this pull request merge on its own.
4. Update the copy in the same pull request. Sync passes, and Terraform Policy denies 1.5.0 too.

"One reviewed pull request, and every team on 1.5.0 gets a clear message on their next plan. They can't drift back to it."

(It runs in a temporary copy, so the real catalog is untouched.)

## Questions you may get

- **Why two engines?** Terraform Policy is the one that enforces, inside HCP. The Python validator needs nothing but Python, so it runs anywhere for local checks and audits, and it's a second implementation that cross-checks the rules.
- **Why keep a copy of the catalog in the policy?** Terraform Policy can't read files. The sync test makes drift impossible to merge.
- **Can a team just change the policy or the catalog?** No. They live in `platform-guardrails`, where `main` needs 2 approvals, a default reviewer and a passing build, and only `iod-platform` can merge (`guardrails/bitbucket`).
- **Can a team publish its own module?** Only `iod-platform` can publish to the registry or write to module repos.
- **What if a team needs a module that isn't approved?** It goes through the platform team: review it, add it to the catalog, publish.
- **What stops someone skipping HCP and running Terraform locally?** That's Layer 3. Only HCP runs of the team's workspace get cloud credentials, and the SCPs and Azure RBAC deny everyone else.
- **Is this live in our HCP org?** Not yet. This demo runs the same policy files and the real catalog locally; the HCP rollout is the next step.

## If something goes wrong

- `tfpolicy` missing or broken: run with `--tfpolicy /nonexistent` and present the Python column; say Terraform Policy shows the same messages (the scenario table above).
- Show the tests instead: `make policy-test` (35 + 4 cases) and `make tfpolicy-test` (23 cases).
