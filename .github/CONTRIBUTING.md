# Contributing to DITCSet

Start with the [worker count example](../README.md) and the
[causality guide](../guides/causality.md). A small trace of the writes,
reads and deliveries involved is often the clearest way to explain a bug.
Please use the [private reporting process](SECURITY.md) for security issues.

## Local development

Use the Erlang and Elixir versions in `.tool-versions`. Install Hex for
your development environment and use Just to run the same checks as CI.
Run `just deps` to fetch locked dependencies. If you use mise and want
Lefthook to check commits and pushes, run `just setup` in this checkout.

| Command | What it checks |
| --- | --- |
| `just test` | Fast ExUnit suite |
| `just test-extended` | All tests, including exhaustive and seeded campaigns |
| `just coverage` | Full suite with coverage in `cover/` |
| `mix ci.check` | Dependencies, formatting, compilation, Credo, ExDoc and Dialyzer |
| `mix precommit` | The above plus tests, package verification and consumer checks |
| `just quality` | All checks including documentation, workflows, security and benchmarks |

The additional checks use Python 3.9 or newer, Node.js with npx,
actionlint, ShellCheck and Gitleaks. CI pins the Linux tools in
`.github/tools.lock`. Use `just --list` for individual checks.

## Changes and tests

- Keep runtime operations pure. Scope development and test dependencies
  to the environments that need them.
- Include a failing example for a bug. Model expected live versions and
  removals independently. Include a seed for randomized failures.
- Use `DITC_SEED=17 DITC_STEPS=96 mix test test/differential_test.exs --only extended`
  to replay one campaign. Substitute the failing seed and prefix.
- Update the relevant guide and changelog. For wire changes, include
  handwritten packets, malformed cases and compatibility implications.
- Describe any changed ownership, recovery or trust assumptions. Report
  what you ran and which versions you exercised.
