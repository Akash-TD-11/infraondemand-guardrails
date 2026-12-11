#!/usr/bin/env bash
# terraform init with platform-owned backend settings. State is reachable only
# by the pipeline identities (see guardrails/), so local applies cannot lock or
# write state.
set -euo pipefail

: "${CLOUD:?}" "${IOD_ENV:?}" "${GITHUB_REPOSITORY:?}"
key="${GITHUB_REPOSITORY}/${IOD_ENV}/terraform.tfstate"

case "$CLOUD" in
  aws)
    terraform init -input=false \
      -backend-config="bucket=${AWS_STATE_BUCKET_PREFIX}-${AWS_ACCOUNT_ID}" \
      -backend-config="key=${key}" \
      -backend-config="region=${AWS_REGION}" \
      -backend-config="encrypt=true" \
      -backend-config="use_lockfile=true"
    ;;
  azure)
    terraform init -input=false \
      -backend-config="resource_group_name=${AZURE_STATE_RG}" \
      -backend-config="storage_account_name=${AZURE_STATE_ACCOUNT}" \
      -backend-config="container_name=tfstate-${AZURE_TEAM}" \
      -backend-config="key=${key}" \
      -backend-config="use_oidc=true" \
      -backend-config="use_azuread_auth=true" \
      -backend-config="tenant_id=${AZURE_TENANT_ID}" \
      -backend-config="client_id=${ARM_CLIENT_ID}" \
      -backend-config="subscription_id=${ARM_SUBSCRIPTION_ID}"
    ;;
  *) echo "unknown cloud: $CLOUD" >&2; exit 1 ;;
esac
