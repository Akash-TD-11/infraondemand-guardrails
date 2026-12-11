# Layer 2 - Pipeline policy: provenance and cost tags on every taggable resource.
# Provenance tags let any resource be traced to module, version and pipeline run.
# Data: data.iod (catalog.json), data.iod_run.pipeline_run (written by the pipeline)
package terraform.iod.tags

import rego.v1

required := {t | some t in data.iod.required_tags}

changing(rc) if {
	rc.mode == "managed"
	some action in rc.change.actions
	action in {"create", "update"}
}

# A resource is taggable if its schema has a `tags` attribute.
taggable(rc) if "tags" in {k | some k, _ in rc.change.after}

# AWS exposes provider default_tags merged into tags_all; Azure only has tags.
effective_tags(rc) := t if {
	t := rc.change.after.tags_all
	is_object(t)
} else := t if {
	t := rc.change.after.tags
	is_object(t)
} else := {}

deny contains msg if {
	some rc in input.resource_changes
	changing(rc)
	taggable(rc)
	missing := required - {k | some k, _ in effective_tags(rc)}
	count(missing) > 0
	msg := sprintf("%s: missing required tags %v", [rc.address, sort(missing)])
}

# The run tag must be the real run of *this* pipeline, not a copied value.
deny contains msg if {
	run := data.iod_run.pipeline_run
	some rc in input.resource_changes
	changing(rc)
	taggable(rc)
	tag := effective_tags(rc)["iod-pipeline-run"]
	tag != run
	msg := sprintf("%s: iod-pipeline-run is '%s' but this run is '%s'", [rc.address, tag, run])
}

# The module tags must match the module call that actually created the resource.
deny contains msg if {
	some rc in input.resource_changes
	changing(rc)
	taggable(rc)
	call_name := root_call(rc.module_address)
	call := input.configuration.root_module.module_calls[call_name]
	expected := trim_prefix(call.source, data.iod.registry_prefix)
	tag := effective_tags(rc)["iod-module"]
	tag != expected
	msg := sprintf("%s: iod-module tag '%s' does not match module source '%s'", [rc.address, tag, expected])
}

deny contains msg if {
	some rc in input.resource_changes
	changing(rc)
	taggable(rc)
	call_name := root_call(rc.module_address)
	call := input.configuration.root_module.module_calls[call_name]
	expected := trim_space(trim_left(call.version_constraint, "= "))
	tag := effective_tags(rc)["iod-module-version"]
	tag != expected
	msg := sprintf("%s: iod-module-version tag '%s' does not match pinned version '%s'", [rc.address, tag, expected])
}

# "module.app[0].module.inner" -> "app"
root_call(addr) := regex.find_all_string_submatch_n(`^module\.([^.\[]+)`, addr, 1)[0][1]
