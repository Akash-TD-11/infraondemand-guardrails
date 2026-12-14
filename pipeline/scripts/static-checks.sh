#!/usr/bin/env bash
# Fast pre-plan checks on business-team Terraform. They fail early with a clear
# message. The authoritative checks are the pipeline policy
# (policy/python-validator/iod_policy.py) run on the plan.
set -euo pipefail

dir="${1:-.}"
prefix="${IOD_REGISTRY_PREFIX:-app.terraform.io/infraondemand/}"
fail=0

err() { echo "::error file=$1::$2"; fail=1; }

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
  # Backend settings come from the pipeline only. Teams declare an empty block.
  if awk '/backend[[:space:]]+"/{ if ($0 !~ /}/) b=1; next } b&&/}/{b=0} b&&/=/{found=1} END{exit !found}' "$f"; then
    err "$f" "backend must be an empty block (e.g. backend \"s3\" {}); the pipeline supplies its configuration"
  fi
done

# Local modules in sub-folders bypass the registry.
if find "$dir" -mindepth 2 -name '*.tf' -not -path '*/.terraform/*' | grep -q .; then
  err "$dir" "nested .tf files (local modules) are not allowed; publish to the registry instead"
fi

exit $fail
