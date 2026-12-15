TF_DIRS := registry guardrails/hcp guardrails/aws/org-scps guardrails/aws/pipeline-roles guardrails/azure \
           detection/aws/member detection/aws/central detection/azure modules/terraform-aws-s3-bucket

# Folders with tests/*.tftest.hcl (mocked providers, no cloud credentials)
TF_TEST_DIRS := registry guardrails/hcp guardrails/aws/org-scps guardrails/aws/pipeline-roles guardrails/azure \
                detection/aws/member detection/aws/central detection/azure modules/terraform-aws-s3-bucket

.PHONY: test test-local policy-test tfpolicy-test bitbucket-test demo-registry demo-python lambda-test script-test tf-test module-test validate e2e-local

## Everything (python3 + terraform). Pipeline policy is the Python validator.
test: policy-test test-local

## Everything except the pipeline policy suite
test-local: lambda-test script-test bitbucket-test module-test tf-test validate

## Local run of the 15 E2E cases that need no cloud (needs terraform + python3)
# Reuse downloaded providers between runs (throwaway workspaces, so ignoring the lock file is safe).
e2e-local:
	mkdir -p $(HOME)/.terraform.d/plugin-cache
	TF_PLUGIN_CACHE_DIR=$${TF_PLUGIN_CACHE_DIR:-$(HOME)/.terraform.d/plugin-cache} TF_PLUGIN_CACHE_MAY_BREAK_DEPENDENCY_LOCK_FILE=true \
	  python3 -I tests/e2e_local/run_e2e.py

policy-test:
	python3 -I policy/python-validator/tests/test_iod_policy.py
	python3 -I policy/terraform-policy/tests/test_catalog_sync.py

## Terraform Policy (HCP Terraform) suite; needs tfpolicy >= 0.5 and terraform >= 1.16
## Module policies run at the setup stage (before init); resource policies at plan.
TFPOLICY ?= tfpolicy
TFP := policy/terraform-policy
tfpolicy-test:
	$(TFPOLICY) validate --policies=$(TFP)/policies/setup
	$(TFPOLICY) validate --policies=$(TFP)/policies/plan
	$(TFPOLICY) test --policies=$(TFP)/policies/setup --tests=$(TFP)/tests/setup --evaluation-stage=setup
	$(TFPOLICY) test --policies=$(TFP)/policies/plan --tests=$(TFP)/tests/plan --evaluation-stage=plan

lambda-test:
	python3 -I detection/lambda/test_shadow_detector.py

bitbucket-test:
	python3 -I guardrails/bitbucket/test_repo_settings.py

script-test:
	python3 -I tests/test_scripts.py

module-test:
	bash pipeline/scripts/module-contract.sh modules/terraform-aws-s3-bucket terraform-aws-s3-bucket

tf-test:
	@for d in $(TF_TEST_DIRS); do echo "== $$d"; (cd $$d && terraform init -backend=false -input=false >/dev/null && terraform test -no-color) || exit 1; done

validate:
	@for d in $(TF_DIRS); do (cd $$d && terraform init -backend=false -input=false >/dev/null && terraform validate -no-color) || exit 1; done
	terraform fmt -check -recursive .
	bash pipeline/scripts/static-checks.sh examples/team-app

## Layer 1 demo: one catalog, two policy engines (PAUSE=1 to step through)
demo-registry:
	python3 -I demo/registry_demo.py $(if $(PAUSE),--pause) $(if $(TFPOLICY_BIN),--tfpolicy $(TFPOLICY_BIN))

## Layer 1 demo of the Python validator alone (PAUSE=1 to step through, QUICK=1 to skip terraform)
demo-python:
	python3 -I demo/python_validator_demo.py $(if $(PAUSE),--pause) $(if $(QUICK),--quick)
