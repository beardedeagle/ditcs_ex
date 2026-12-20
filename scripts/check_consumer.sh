#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
unset MIX_BUILD_ROOT MIX_BUILD_PATH MIX_DEPS_PATH MIX_ENV
DITCSET_PATH=$(cd "${1:-.}" && pwd)
export DITCSET_PATH
mkdir -p tmp
consumer=$(mktemp -d "$PWD/tmp/consumer.XXXXXXXX")
trap 'rm -rf "$consumer"' EXIT
cat > "$consumer/mix.exs" <<'MIX'
defmodule Consumer.MixProject do
  use Mix.Project
  def project do
    [app: :consumer, version: "0.0.1", deps: [{:ditcset, path: System.fetch_env!("DITCSET_PATH")}]]
  end
end
MIX
(
  cd "$consumer"
  mix compile --warnings-as-errors
  mix run --no-start ../../scripts/consumer.exs
)
