TF_DIRS := registry guardrails/github guardrails/aws/org-scps guardrails/aws/pipeline-roles guardrails/azure \
           detection/aws/member detection/aws/central detection/azure modules/terraform-aws-s3-bucket

# Folders with tests/*.tftest.hcl (mocked providers, no cloud credentials)
TF_TEST_DIRS := registry guardrails/aws/org-scps guardrails/aws/pipeline-roles guardrails/azure \
                detection/aws/member detection/aws/central detection/azure modules/terraform-aws-s3-bucket

.PHONY: test test-local policy-test lambda-test script-test tf-test module-test validate e2e-local

## Everything (needs opa on PATH)
test: policy-test test-local

## Everything except the OPA suite
test-local: lambda-test script-test module-test tf-test validate

## Local run of the 15 E2E cases that need no cloud (needs terraform + conftest)
e2e-local:
	python3 -I tests/e2e_local/run_e2e.py

policy-test:
	opa test policy/terraform -v

lambda-test:
	python3 -I detection/lambda/test_shadow_detector.py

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
