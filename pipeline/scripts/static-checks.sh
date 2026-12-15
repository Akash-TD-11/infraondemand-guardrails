#!/usr/bin/env bash
# Fast checks on business-team Terraform, run by the team repo's Bitbucket
# pull-request pipeline (pipeline/bitbucket/team-pipelines.yml). They fail early
# with a clear message, and catch what Terraform Policy cannot see (provisioners,
# the external data source). The authoritative checks are the Terraform Policy
# sets HCP Terraform runs on every plan.
set -euo pipefail

dir="${1:-.}"
prefix="${IOD_REGISTRY_PREFIX:-app.terraform.io/infraondemand/}"
fail=0

err() { echo "ERROR: $1: $2"; fail=1; }

shopt -s nullglob
for f in "$dir"/*.tf; do
  # Raw resources (data sources are fine).
  if grep -nE '^\s*resource\s+"' "$f" >/dev/null; then
    err "$f" "raw 'resource' blocks are not allowed; use an approved infraondemand module"
  fi
  # Module sources outside the private registry (git::, github.com, ./local, public registry).
  while IFS= read -r src; do
    [[ "$src" == "$prefix"* ]] || err "$f" "module source '$src' is not from $prefix"
  done < <(awk '/^[[:space:]]*module[[:space:]]+"/{m=1} m&&/^[[:space:]]*source[[:space:]]*=/{match($0,/"[^"]+"/); print substr($0,RSTART+1,RLENGTH-2); m=0}' "$f")
  # Code execution on the runner, which holds cloud credentials.
  if grep -nE 'local-exec|remote-exec|data\s+"external"' "$f" >/dev/null; then
    err "$f" "provisioners and the external data source are not allowed"
  fi
  # State belongs to the HCP Terraform workspace. A backend or cloud block
  # would point local runs somewhere else.
  if grep -nE '^[[:space:]]*(backend[[:space:]]+"|cloud[[:space:]]*\{)' "$f" >/dev/null; then
    err "$f" "backend and cloud blocks are not allowed; the HCP Terraform workspace owns state"
  fi
done

# Local modules in sub-folders bypass the registry.
if find "$dir" -mindepth 2 -name '*.tf' -not -path '*/.terraform/*' | grep -q .; then
  err "$dir" "nested .tf files (local modules) are not allowed; publish to the registry instead"
fi

exit $fail
