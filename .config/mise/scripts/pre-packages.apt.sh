#!/bin/sh

set -eu

script_directory="$(CDPATH='' cd "$(dirname "$0")" && pwd)"
. "$script_directory/lib/system.sh"

sh "$script_directory/setup-docker-apt.sh"

repository_changed=false

# Packages rewrite these keyrings, and apt rejects two Signed-By values for one repository
if ! grep -rqs downloads.claude.ai/claude-desktop/apt/stable /etc/apt/sources.list*; then
  run_as_root curl -fsSL https://downloads.claude.ai/claude-desktop/key.asc \
    -o /usr/share/keyrings/claude-desktop-archive-keyring.asc
  printf '%s\n' \
    "Types: deb" \
    "URIs: https://downloads.claude.ai/claude-desktop/apt/stable" \
    "Suites: stable" \
    "Components: main" \
    "Architectures: $(dpkg --print-architecture)" \
    "Signed-By: /usr/share/keyrings/claude-desktop-archive-keyring.asc" \
    | run_as_root tee /etc/apt/sources.list.d/claude-desktop.sources > /dev/null
  repository_changed=true
fi

if ! grep -rqs persistent.oaistatic.com/codex-app-prod/linux/deb /etc/apt/sources.list*; then
  run_as_root curl -fsSL \
    https://persistent.oaistatic.com/codex-app-prod/linux/repository-signing-key.gpg \
    -o /usr/share/keyrings/chatgpt-archive-keyring.gpg
  printf '%s\n' \
    "Types: deb" \
    "URIs: https://persistent.oaistatic.com/codex-app-prod/linux/deb" \
    "Suites: stable" \
    "Components: main" \
    "Architectures: $(dpkg --print-architecture)" \
    "Signed-By: /usr/share/keyrings/chatgpt-archive-keyring.gpg" \
    | run_as_root tee /etc/apt/sources.list.d/chatgpt.sources > /dev/null
  repository_changed=true
fi

if [ "$repository_changed" = true ]; then
  run_as_root apt-get update
fi
