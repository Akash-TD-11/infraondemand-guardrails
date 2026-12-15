# Demo: Layer 1, Registry. The Python solution

**Length:** about 10 minutes. **Message:** one small Python script, with nothing to install, reads the team's Terraform plan and the platform's catalog, and gives a clear allowed/denied answer that any pipeline can act on.

The companion demo `REGISTRY_DEMO.md` shows this validator side by side with Terraform Policy. Use this one when the audience wants to see how the Python solution works.

## Before the demo (once)

```bash
cd infraondemand-guardrails
make demo-python          # dry run: ~45 s the first time (downloads the AWS provider), then ~3 s
```

- Needs `python3` and `terraform`. No cloud account: the plan uses fake AWS credentials and creates nothing.
- No network at the venue? Run `make demo-python QUICK=1` to use a hand-built plan JSON with the same shape. Run it once beforehand with network to cache the provider if you want the real plan.
- Large terminal font, wide window. Have `registry/catalog.json` and `policy/python-validator/iod_policy.py` open in the editor.

## Run it live

```bash
make demo-python PAUSE=1          # Enter between steps
# or: python3 -I demo/python_validator_demo.py --pause [--only A,B,G] [--quick]
```

## Talk track

### 1. What it is (1 min, opening screen)
"This is `iod_policy.py`: about 200 lines of plain Python, standard library only. It takes two inputs: the plan Terraform produces, and our catalog. It prints one line per problem and exits 0 when the plan is allowed, 1 when it's denied, and 2 when it can't evaluate."

Point at the catalog on screen: four approved modules, a minimum version each, and blocked versions.

### 2. A real plan (1 min, Step 1)
- "This is a real `terraform plan` of a team repo using our S3 module: six resources. Then `terraform show -json` turns it into JSON."
- Point at the excerpt: "For the registry rules, the validator reads every module call the team wrote: where it comes from (`source`) and which version (`version_constraint`)."
- If asked: offline, the module is installed from a local copy and its registry address is written into the plan, which is what a registry install looks like.

### 3. Seven scenarios (5 min, Step 2)
| | Team writes | What to say |
|---|---|---|
| **A** | approved module `1.5.0` | "Allowed, exit 0. This is what most teams see every day." |
| **B** | public `terraform-aws-modules/s3-bucket/aws` | "Denied: not our registry. And notice the second line: a public module doesn't carry our provenance tags, so we couldn't trace or cost what it creates." |
| **C** | a forked git repo | "Same: a fork skips every review, and the tags are missing too." |
| **D** | `infraondemand/experimental/aws` | "It's published in our registry, but nobody approved it. The catalog decides, not the registry." |
| **E** | `~> 1.5` | "A range would silently pull new releases into production. We need an exact pin so every resource maps to one tested version." |
| **F** | `1.3.9` | "Older than the security baseline. The message tells the team the minimum." |
| **G** | `1.4.1` | "Known defect, blocked." |

"Every message names the module and says what's wrong, so a team can fix it without asking us."

### 4. Block a version live (1.5 min, Step 3)
"Say we find a defect in 1.5.0, the version teams use today. We add it to `blocked_versions`, one line in `catalog.json`. Run the same plan that was allowed a minute ago: denied. Nothing to deploy and nothing to sync: the validator reads the catalog on every run."

### 5. Built for pipelines (1.5 min, Step 4)
- `--format json` gives `passed` and a list of `violations`, for dashboards or PR comments.
- Exit codes: 0 allowed, 1 denied, **2 if the input is broken**. A broken or missing plan is never treated as a pass.
- "Because it's just a script with exit codes, any CI can use it: Bitbucket Pipelines, Jenkins, or an HCP Terraform run task."

## Questions you may get

- **Why Python and not a policy engine?** No engine to install, learn or upgrade: anyone who reads Python can review the rules. It's covered by 36 unit tests (`make policy-test`), including every case from the old OPA suite.
- **Where does it run today?** In HCP Terraform, Terraform Policy is the enforcing check. The Python validator gives the same answers (see `REGISTRY_DEMO.md`) and runs anywhere: on a laptop before pushing, in audits, or as an HCP run task.
- **Who can change the catalog?** Only the platform team, through a reviewed pull request: 2 approvals, a passing build, and merges by `iod-platform` only.
- **Can a team fake the plan JSON?** Where it gates a deploy, the pipeline produces the plan, not the team. Run locally, it's a self-check.
- **What about tags, raw resources, the run tag?** The same script checks those too (Layer 2). Today's demo is the registry part.

## If something goes wrong

- `terraform` fails or there's no network: the demo falls back to `--quick` automatically and says so.
- Show the tests instead: `make policy-test` (36 validator cases + 4 catalog-sync cases).
