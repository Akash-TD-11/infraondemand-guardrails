package terraform.iod_test

import rego.v1

import data.terraform.iod.modules
import data.terraform.iod.tags

catalog := {
	"registry_prefix": "app.terraform.io/infraondemand/",
	"required_tags": ["iod-module", "iod-module-version", "iod-pipeline-run", "owner", "cost-center", "environment"],
	"approved_modules": {"s3-bucket/aws": {"min_version": "1.4.0", "blocked_versions": ["1.4.1"]}},
}

run := {"pipeline_run": "https://github.com/acme/payments/actions/runs/42/attempts/1"}

good_tags := {
	"iod-module": "s3-bucket/aws",
	"iod-module-version": "1.5.0",
	"iod-pipeline-run": "https://github.com/acme/payments/actions/runs/42/attempts/1",
	"owner": "payments",
	"cost-center": "cc-1234",
	"environment": "prod",
}

plan(source, version, address, module_address, tag_map) := {
	"configuration": {"root_module": {"module_calls": {"data": {"source": source, "version_constraint": version}}}},
	"resource_changes": [{
		"address": address,
		"module_address": module_address,
		"mode": "managed",
		"type": "aws_s3_bucket",
		"change": {"actions": ["create"], "after": {"bucket": "x", "tags": tag_map, "tags_all": tag_map}},
	}],
}

good_plan := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.aws_s3_bucket.this", "module.data", good_tags)

all_denies(p) := d if {
	m := modules.deny with input as p with data.iod as catalog
	t := tags.deny with input as p with data.iod as catalog with data.iod_run as run
	d := m | t
}

test_compliant_plan_passes if {
	count(modules.deny) == 0 with input as good_plan with data.iod as catalog
	count(tags.deny) == 0 with input as good_plan with data.iod as catalog with data.iod_run as run
}

test_raw_resource_denied if {
	p := {
		"configuration": {"root_module": {}},
		"resource_changes": [{"address": "aws_s3_bucket.raw", "mode": "managed", "type": "aws_s3_bucket", "change": {"actions": ["create"], "after": {"bucket": "x"}}}],
	}
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "raw resources are not allowed")
}

test_raw_resource_delete_allowed if {
	p := {
		"configuration": {"root_module": {}},
		"resource_changes": [{"address": "aws_s3_bucket.raw", "mode": "managed", "type": "aws_s3_bucket", "change": {"actions": ["delete"], "after": null}}],
	}
	count(modules.deny) == 0 with input as p with data.iod as catalog
}

test_public_module_denied if {
	p := plan("terraform-aws-modules/s3-bucket/aws", "4.1.0", "module.data.aws_s3_bucket.this", "module.data", good_tags)
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "is not the infraondemand registry")
}

test_git_fork_denied if {
	p := plan("git::https://github.com/someone/fork.git?ref=main", null, "module.data.aws_s3_bucket.this", "module.data", good_tags)
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "is not the infraondemand registry")
}

test_uncatalogued_module_denied if {
	p := plan("app.terraform.io/infraondemand/experimental/aws", "0.1.0", "module.data.aws_s3_bucket.this", "module.data", good_tags)
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "not in the approved module catalog")
}

test_unpinned_version_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "~> 1.5", "module.data.aws_s3_bucket.this", "module.data", good_tags)
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "must be pinned exactly")
}

test_old_version_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.3.9", "module.data.aws_s3_bucket.this", "module.data", object.union(good_tags, {"iod-module-version": "1.3.9"}))
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "below the minimum")
}

test_blocked_version_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "= 1.4.1", "module.data.aws_s3_bucket.this", "module.data", object.union(good_tags, {"iod-module-version": "1.4.1"}))
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "is blocked")
}

test_external_data_source_denied if {
	p := {"configuration": {"root_module": {"resources": [{"address": "data.external.x", "mode": "data", "type": "external"}]}}, "resource_changes": []}
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "not allowed in business-team code")
}

test_missing_tags_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.aws_s3_bucket.this", "module.data", object.remove(good_tags, ["cost-center", "owner"]))
	some msg in all_denies(p)
	contains(msg, "missing required tags")
	contains(msg, "cost-center")
}

test_wrong_pipeline_run_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.aws_s3_bucket.this", "module.data", object.union(good_tags, {"iod-pipeline-run": "local"}))
	some msg in all_denies(p)
	contains(msg, "iod-pipeline-run is 'local'")
}

test_spoofed_module_tag_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.aws_s3_bucket.this", "module.data", object.union(good_tags, {"iod-module": "vpc/aws"}))
	some msg in all_denies(p)
	contains(msg, "does not match module source")
}

test_counted_module_address_resolves if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data[0].aws_s3_bucket.this", "module.data[0]", object.union(good_tags, {"iod-module-version": "9.9.9"}))
	some msg in all_denies(p)
	contains(msg, "does not match pinned version")
}

test_untaggable_resource_ignored if {
	p := {
		"configuration": good_plan.configuration,
		"resource_changes": [{"address": "module.data.aws_s3_bucket_policy.this", "module_address": "module.data", "mode": "managed", "type": "aws_s3_bucket_policy", "change": {"actions": ["create"], "after": {"policy": "{}"}}}],
	}
	count(all_denies(p)) == 0
}

# ---------------------------------------------------------------------------
# Additional cases
# ---------------------------------------------------------------------------

azure_tags := object.union(good_tags, {"iod-module": "storage-account/azurerm", "iod-module-version": "1.2.0"})

azure_catalog := object.union(catalog, {"approved_modules": {"storage-account/azurerm": {"min_version": "1.2.0", "blocked_versions": []}}})

test_azure_resource_without_tags_all_passes if {
	p := {
		"configuration": {"root_module": {"module_calls": {"st": {"source": "app.terraform.io/infraondemand/storage-account/azurerm", "version_constraint": "1.2.0"}}}},
		"resource_changes": [{
			"address": "module.st.azurerm_storage_account.this", "module_address": "module.st", "mode": "managed",
			"type": "azurerm_storage_account", "change": {"actions": ["create"], "after": {"name": "x", "tags": azure_tags}},
		}],
	}
	count(modules.deny) == 0 with input as p with data.iod as azure_catalog
	count(tags.deny) == 0 with input as p with data.iod as azure_catalog with data.iod_run as run
}

test_one_bad_module_among_good_ones_denied if {
	p := object.union(good_plan, {"configuration": {"root_module": {"module_calls": {
		"data": {"source": "app.terraform.io/infraondemand/s3-bucket/aws", "version_constraint": "1.5.0"},
		"rogue": {"source": "github.com/someone/module", "version_constraint": null},
	}}}})
	denies := modules.deny with input as p with data.iod as catalog
	count(denies) == 1
	some msg in denies
	startswith(msg, "module.rogue")
}

test_exact_pin_with_equals_sign_allowed if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "= 1.5.0", "module.data.aws_s3_bucket.this", "module.data", good_tags)
	count(all_denies(p)) == 0
}

test_update_of_raw_resource_denied if {
	p := {
		"configuration": {"root_module": {}},
		"resource_changes": [{"address": "aws_s3_bucket.legacy", "mode": "managed", "type": "aws_s3_bucket", "change": {"actions": ["update"], "after": {"bucket": "x"}}}],
	}
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "aws_s3_bucket.legacy")
}

test_no_op_raw_resource_ignored if {
	p := {
		"configuration": {"root_module": {}},
		"resource_changes": [{"address": "aws_s3_bucket.legacy", "mode": "managed", "type": "aws_s3_bucket", "change": {"actions": ["no-op"], "after": {"bucket": "x"}}}],
	}
	count(modules.deny) == 0 with input as p with data.iod as catalog
}

test_root_data_source_allowed if {
	p := object.union(good_plan, {"configuration": {"root_module": {"resources": [{"address": "data.aws_caller_identity.me", "mode": "data", "type": "aws_caller_identity"}]}}})
	count(all_denies(p)) == 0
}

test_null_resource_at_root_denied if {
	p := {"configuration": {"root_module": {"resources": [{"address": "null_resource.x", "mode": "managed", "type": "null_resource"}]}}, "resource_changes": []}
	some msg in modules.deny with input as p with data.iod as catalog
	contains(msg, "null_resource")
}

test_nested_module_resource_traced_to_root_call if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.module.inner.aws_s3_bucket.this", "module.data.module.inner", good_tags)
	count(all_denies(p)) == 0
}

test_for_each_module_key_resolves if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data[\"eu.west\"].aws_s3_bucket.this", "module.data[\"eu.west\"]", good_tags)
	count(all_denies(p)) == 0
}

test_tag_update_that_drops_provenance_denied if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.aws_s3_bucket.this", "module.data", object.remove(good_tags, ["iod-module"]))
	p2 := json.patch(p, [{"op": "replace", "path": "/resource_changes/0/change/actions", "value": ["update"]}])
	some msg in all_denies(p2)
	contains(msg, "missing required tags")
}

test_run_check_skipped_without_run_data if {
	# Lets teams run the policy locally without pipeline data.
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.5.0", "module.data.aws_s3_bucket.this", "module.data", object.union(good_tags, {"iod-pipeline-run": "local"}))
	count(tags.deny) == 0 with input as p with data.iod as catalog
}

test_minimum_version_boundary_allowed if {
	p := plan("app.terraform.io/infraondemand/s3-bucket/aws", "1.4.0", "module.data.aws_s3_bucket.this", "module.data", object.union(good_tags, {"iod-module-version": "1.4.0"}))
	count(all_denies(p)) == 0
}
