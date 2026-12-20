#!/usr/bin/env bash
# Install only on the disposable Linux x86-64 CI runner.
set -euo pipefail
[[ $(uname -sm) == 'Linux x86_64' ]]
bin=$(mktemp -d "${RUNNER_TEMP:?}/ditcset-tools.XXXXXXXX")
while read -r name digest asset member; do
  curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 \
    "https://github.com/$asset" -o "$bin/$name.tar.gz"
  printf '%s  %s\n' "$digest" "$bin/$name.tar.gz" | sha256sum --check --status
  tar -xOzf "$bin/$name.tar.gz" "$member" > "$bin/$name"
  chmod 755 "$bin/$name"
done < .github/tools.lock
printf '%s\n' "$bin" >> "${GITHUB_PATH:?}"
