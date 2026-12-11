# Layer 2 - Pipeline policy: only approved, pinned infraondemand modules.
# Input: `terraform show -json tfplan`
# Data:  registry/catalog.json (data.iod)
package terraform.iod.modules

import rego.v1

prefix := data.iod.registry_prefix

root := input.configuration.root_module

# Strip "<prefix>" from "app.terraform.io/infraondemand/s3-bucket/aws" -> "s3-bucket/aws"
module_key(source) := trim_prefix(source, prefix)

version_of(call) := trim_space(trim_left(call.version_constraint, "= "))

# 1. No raw resources outside a module. Deletes are allowed so teams can
#    migrate existing raw resources into modules.
deny contains msg if {
	some rc in input.resource_changes
	rc.mode == "managed"
	not startswith(rc.address, "module.")
	some action in rc.change.actions
	action in {"create", "update"}
	msg := sprintf("%s: raw resources are not allowed; provision through an approved infraondemand module", [rc.address])
}

# 2. Escape hatches that run arbitrary code on the runner are banned at root.
deny contains msg if {
	some r in root.resources
	r.type in {"external", "null_resource", "terraform_data"}
	msg := sprintf("%s: '%s' is not allowed in business-team code", [r.address, r.type])
}

# 3. Every module must come from the infraondemand private registry.
deny contains msg if {
	some name, call in root.module_calls
	not startswith(call.source, prefix)
	msg := sprintf("module.%s: source '%s' is not the infraondemand registry (%s...)", [name, call.source, prefix])
}

# 4. ...and must be in the approved catalog (not just any module in the org).
deny contains msg if {
	some name, call in root.module_calls
	startswith(call.source, prefix)
	not data.iod.approved_modules[module_key(call.source)]
	msg := sprintf("module.%s: '%s' is not in the approved module catalog", [name, module_key(call.source)])
}

# 5. Version must be pinned exactly, so every resource maps to one version.
deny contains msg if {
	some name, call in root.module_calls
	startswith(call.source, prefix)
	not pinned(call)
	msg := sprintf("module.%s: version must be pinned exactly (e.g. version = \"1.5.0\"), got '%v'", [name, object.get(call, "version_constraint", "<none>")])
}

# 6. Version must be at or above the minimum and not blocked.
deny contains msg if {
	some name, call in root.module_calls
	pinned(call)
	entry := data.iod.approved_modules[module_key(call.source)]
	semver.compare(version_of(call), entry.min_version) < 0
	msg := sprintf("module.%s: version %s is below the minimum approved version %s", [name, version_of(call), entry.min_version])
}

deny contains msg if {
	some name, call in root.module_calls
	pinned(call)
	entry := data.iod.approved_modules[module_key(call.source)]
	version_of(call) in entry.blocked_versions
	msg := sprintf("module.%s: version %s is blocked (known defect or vulnerability)", [name, version_of(call)])
}

pinned(call) if regex.match(`^=?\s*\d+\.\d+\.\d+$`, call.version_constraint)
