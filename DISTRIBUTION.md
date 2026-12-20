# Distribution

DITCSet is experimental. The Elixir implementation is available under the
Apache License, Version 2.0. CI does not publish packages. For development,
use a local Mix path dependency as shown in the [README](README.md).

## Check the package locally

Run `just test-package` in a clean checkout. The check builds the local
archive, compares every packaged file with the checkout, including
`LICENSE` and `CITATION.cff`, and compiles the unpacked project in
production mode. It then runs the README examples from a temporary
consumer. Test helpers, repository automation and development dependencies
stay outside the runtime package.

Use `just consumer` to exercise the checkout directly. The consumer starts
no library application. It also checks that the test oracle and fault
adapter cannot be loaded.

## Before distributing a release

Review the package metadata, version and changelog.
Run the full runtime matrix and inspect the tested package. A local
checksum detects changes only when obtained independently from a trusted
source. It provides no proof of a publisher's identity.

Keep signing, publishing a release and publishing to Hex separate from
local package validation.
