#!/usr/bin/env bash
# Installs pinned, checksum-verified tools into /usr/local/bin for Bitbucket
# Pipelines steps (Debian-based images). Usage: install-tools.sh terraform [tfpolicy]
# Bump a version together with its SHA-256 from the release's SHA256SUMS file.
set -euo pipefail

TERRAFORM_VERSION="1.17.2"
TERRAFORM_SHA256="e6f16b2f0b137ee5729caa8c4e79a3bae4ee261acd198a1fcfa8584a6296605b"
TFPOLICY_VERSION="0.5.0"
TFPOLICY_SHA256="bee5d7e83e196c853bbb7eb46b39a0646d6b044eb1b6dc1fdfaf3a9c9eb6f6df"

install() { # name version sha256
  local name=$1 version=$2 sha=$3 tmp
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/$name.zip" "https://releases.hashicorp.com/${name}/${version}/${name}_${version}_linux_amd64.zip"
  echo "${sha}  $tmp/$name.zip" | sha256sum --check --strict
  unzip -q -o "$tmp/$name.zip" "$name" -d /usr/local/bin
  rm -rf "$tmp"
  "$name" version | head -1
}

for tool in "$@"; do
  case "$tool" in
    terraform) install terraform "$TERRAFORM_VERSION" "$TERRAFORM_SHA256" ;;
    tfpolicy) install tfpolicy "$TFPOLICY_VERSION" "$TFPOLICY_SHA256" ;;
    *) echo "unknown tool: $tool" >&2; exit 1 ;;
  esac
done
