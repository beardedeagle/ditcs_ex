set shell := ["bash", "-euo", "pipefail", "-c"]

default:
    @just --list

# Opt in to checkout-local Git hooks.
setup: deps
    lefthook install

deps:
    mix deps.get --check-locked

fmt:
    mix format

fmt-check:
    mix format --check-formatted

build:
    mix compile --warnings-as-errors
    MIX_ENV=test mix compile --warnings-as-errors

credo:
    mix credo --strict

dialyzer:
    mix dialyzer

audit:
    mix deps.unlock --check-unused
    mix hex.audit

test:
    mix test --warnings-as-errors

test-extended:
    mix test --include extended --warnings-as-errors

test-properties:
    mix test test/codec_property_test.exs test/differential_test.exs --include extended --warnings-as-errors

coverage:
    mix test --include extended --warnings-as-errors --cover

docs:
    mix docs --warnings-as-errors

lint-md:
    npx --yes markdownlint-cli2@0.24.2 'README.md' 'CHANGELOG.md' 'CONFORMANCE.md' 'DISTRIBUTION.md' 'guides/**/*.md' '.github/**/*.md'

check-links: docs
    python3 .github/scripts/check-docs.py

docs-check: lint-md check-links

bench:
    mix run --no-start bench/compare.exs

consumer:
    sh scripts/check_consumer.sh

package:
    mix hex.build

test-package: package
    sh scripts/check_package.sh

workflow-security:
    actionlint .github/workflows/*.yml
    shellcheck scripts/*.sh .github/scripts/*.sh
    bash .github/scripts/check-action-pins.sh

security: audit
    gitleaks git --redact --no-banner .

pre-commit: fmt-check credo lint-md workflow-security

check: deps audit fmt-check build credo docs dialyzer

ci-elixir: check test-extended consumer test-package

quality: ci-elixir docs-check workflow-security security bench
