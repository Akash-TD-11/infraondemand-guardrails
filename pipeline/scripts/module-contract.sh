#!/usr/bin/env bash
# Checks a module repo against the infraondemand module contract.
# Usage: module-contract.sh <module-dir> <repo-name> [release-tag]
#   repo-name   terraform-<provider>-<name>, e.g. terraform-aws-s3-bucket
#   release-tag e.g. v1.5.0 (only on tag builds)
set -euo pipefail

dir="$1"; repo="$2"; tag="${3:-}"
fail=0
err() { echo "::error::$1"; fail=1; }

[[ "$repo" =~ ^terraform-([a-z0-9]+)-([a-z0-9-]+)$ ]] || { err "repo must be named terraform-<provider>-<name>"; exit 1; }
provider="${BASH_REMATCH[1]}"; name="${BASH_REMATCH[2]}"
expected_module="${name}/${provider}"

tf=$(cat "$dir"/*.tf)

# 1. Identity: module_name and module_version locals.
module_name=$(sed -nE 's/^[[:space:]]*module_name[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' <<<"$tf" | head -1)
module_version=$(sed -nE 's/^[[:space:]]*module_version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' <<<"$tf" | head -1)
[[ "$module_name" == "$expected_module" ]] || err "local.module_name is '$module_name', expected '$expected_module'"
[[ "$module_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || err "local.module_version must be X.Y.Z, got '$module_version'"
if [[ -n "$tag" && "v$module_version" != "$tag" ]]; then
  err "release tag $tag does not match local.module_version $module_version; bump MODULE_VERSION before tagging"
fi

# 2. Provenance input and tags.
grep -qE '^[[:space:]]*variable[[:space:]]+"iod"' <<<"$tf" || err 'module must declare variable "iod"'
for t in iod-module iod-module-version iod-pipeline-run owner cost-center environment; do
  grep -qE "\"$t\"[[:space:]]*=" <<<"$tf" || err "module must stamp tag '$t' in local.tags"
done

# 3. Inside resource blocks, every tags argument must use local.tags, so a
#    resource cannot silently drop provenance.
bad=$(awk '
  /^resource[[:space:]]+"/ { inres=1; depth=0; res=$2"."$3 }
  inres && /^[[:space:]]*tags[[:space:]]*=/ && $0 !~ /local\.tags/ { print FILENAME ": " res ": " $0 }
  inres { depth += gsub(/{/, "{"); depth -= gsub(/}/, "}"); if (depth == 0) inres=0 }
' "$dir"/*.tf)
[[ -z "$bad" ]] || err "resource tags must use local.tags (or merge(local.tags, ...)): $bad"

# 4. IAM roles must be bounded and namespaced (see guardrails/aws/pipeline-roles).
if grep -qE 'resource[[:space:]]+"aws_iam_role"' <<<"$tf"; then
  grep -q 'permissions_boundary' <<<"$tf" || err "aws_iam_role must set permissions_boundary = var.permissions_boundary_arn"
  grep -qE 'path[[:space:]]*=[[:space:]]*"/iod-workload/"' <<<"$tf" || err 'aws_iam_role must set path = "/iod-workload/"'
fi

# 5. No escape hatches inside approved modules either.
grep -qE 'local-exec|remote-exec|data[[:space:]]+"external"' <<<"$tf" && err "provisioners and the external data source are not allowed in modules"

# 6. Contract tests must exist.
ls "$dir"/tests/*.tftest.hcl >/dev/null 2>&1 || err "module must have tests/*.tftest.hcl contract tests"

[[ $fail -eq 0 ]] && echo "module contract OK: $expected_module $module_version"
exit $fail
