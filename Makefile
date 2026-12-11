TF_DIRS := registry guardrails/github guardrails/aws/org-scps guardrails/aws/pipeline-roles guardrails/azure \
           detection/aws/member detection/aws/central detection/azure modules/terraform-aws-s3-bucket

.PHONY: test policy-test lambda-test module-test validate

test: policy-test lambda-test module-test validate

policy-test:
	opa test policy/terraform -v

lambda-test:
	python3 -I detection/lambda/test_shadow_detector.py

module-test:
	bash pipeline/scripts/module-contract.sh modules/terraform-aws-s3-bucket terraform-aws-s3-bucket
	cd modules/terraform-aws-s3-bucket && terraform init -backend=false -input=false >/dev/null && terraform test

validate:
	@for d in $(TF_DIRS); do (cd $$d && terraform init -backend=false -input=false >/dev/null && terraform validate -no-color) || exit 1; done
	terraform fmt -check -recursive .
	bash pipeline/scripts/static-checks.sh examples/team-app
