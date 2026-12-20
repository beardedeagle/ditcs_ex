# Changelog

## Unreleased

- Reject inconsistent cached request receipts during lazy and eager
  snapshot restore, including the first exact write in a scope.
- Licensed the Elixir implementation under Apache 2.0 and included the
  license and paper citation in the package.
- Added Dotted Interval Tree Clock Sets with forkable writers, exact
  dyadic witnesses and event footprints.
- Added scoped multi-value records, read tokens, atomic writes, observed
  clears and replayable deltas.
- Added explicit and sparse histories, the v1 wire format and a separate
  compact v2 encoding.
- Added conditional ownership decisions and recovery transitions for
  storage adapters.
- Factored shared intervals and added v3 packets for sparse histories
  that exceed the v2 region entry limit.
- Indexed fragmented runs and eliminated unnecessary survivor probes.
- Separated private delta preparation from decisions, derived revisions
  per lineage and shared sequential exact retry histories.
- Added canonical v4 for complete packets that exceed the v2 byte cap
  while meeting its entry limit. Existing packets keep their bytes.
- Linked historical clears and fragmented writes, reused verified retry
  results and reduced copying for gapped appends and small removals.
- Adapted minimum searches to consecutive batches of removals and
  reused matching run directories during mixed-history reconciliation.
- Added v5 gap and length pairs for oversized expanded packets that
  exceed the v4 limits. Existing canonical packets keep their bytes.
