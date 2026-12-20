#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p tmp
package=$(mktemp -d "$PWD/tmp/package.XXXXXXXX")
trap 'rm -rf "$package"' EXIT
mix run --no-start scripts/check_package.exs "$package"
(
  cd "$package"
  unset MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH
  MIX_ENV=prod mix compile --warnings-as-errors
)
sh scripts/check_consumer.sh "$package"
