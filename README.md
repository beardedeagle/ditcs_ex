# DITCSet

DITCSet is an experimental Elixir implementation of Dotted Interval Tree Clock
Sets, a DVVSet-style multi-value causal container on Interval Tree Clocks. The
specification and paper live in
[beardedeagle/ditcs](https://github.com/beardedeagle/ditcs).

Two clients set the worker count to 8 and 12 through the same server. Neither
read the other's change. DITCSet keeps both writes until someone decides what to
replace. The server can split or retire writers without assigning each writer a
permanent counter.

Add `{:ditcset, path: "/absolute/path/to/ditcs_ex"}` to your Mix dependencies.
The library has no runtime dependencies or application process. The examples
below run independently in `iex -S mix`. They model private transitions in
memory. In a live system, commit before sharing any result.

## Which change did the client read?

Use binaries for the namespace, key, incarnation and application payload. Start
one writer per new namespace and one empty record per scope. Use a new
incarnation to reuse a deleted key. Each live binding has its own dot, even when
two payloads match.

```elixir
alias DITCSet, as: D
{:ok, writer} = D.Clock.seed("service")
{:ok, empty} = D.new("service", "workers", "1")
blind = D.blind(empty)

{:ok, writer, first, eight} = D.put(writer, empty, blind, "8")
{_, saved} = D.get(first)
{:ok, writer, both, twelve} = D.put(writer, first, blind, "12")
{:ok, ^both} = D.sync(twelve, eight)

{:ok, writer, pair, sixteen} = D.put(writer, both, saved, "16")
{live, all} = D.get(pair)
["12", "16"] = Enum.sort(Map.values(live))

{:ok, _writer, final, _delta} = D.put(writer, pair, all, "20")
for old <- [eight, twelve, sixteen], do: ({:ok, ^final} = D.sync(final, old))
{resolved, _} = D.get(final)
["20"] = Map.values(resolved)
:ok
```

`get/1` returns the live map and a token covering the complete history,
including removals. `context/1` extracts that token. `combine/2` unions
permitted reads in one scope. A PUT delta carries exactly the client context and
the fresh binding. A receiver may have seen neither. Send the whole delta or the
whole record. Omitting a live binding while sending its history asserts a
removal.

## Two replicas and a late packet

B writes the worker count, then the log level. A receives just the log update
and an anonymous allocation snapshot. A writes and clears its own worker count.
When B's delayed write arrives, it survives.

```elixir
alias DITCSet, as: D
alias DITCSet.Clock
{:ok, seed} = Clock.seed("cluster")
{:ok, b, a} = Clock.fork(seed)
{:ok, workers} = D.new("cluster", "workers", "1")
{:ok, log} = D.new("cluster", "log", "1")
{:ok, b, _, late} = D.put(b, workers, D.blind(workers), "8", :sparse)
{:ok, b, _, packet} = D.put(b, log, D.blind(log), "debug")
{:ok, _log_a} = D.sync(log, packet)
{:ok, a} = Clock.observe(a, Clock.peek(b))
{:ok, _a, local, twelve} = D.put(a, workers, D.blind(workers), "12", :sparse)
{:ok, cleared, _clear} = D.clear(local, D.context(local))
{:ok, ^cleared} = D.sync(cleared, twelve)
{:ok, merged} = D.sync(cleared, late)
{values, _} = D.get(merged)
["8"] = Map.values(values)
:ok
```

`Clock.fork/1` consumes the parent and copies its history to both children.
`Clock.join/2` retires two disjoint writers into one. `Clock.peek/1` and
`Clock.observe/2` share allocation history only. `Clock.event/2` receives before
issuing. It returns the successor, one witness and every changed cell with its
inclusive height range. PUT performs its own allocation. Do not issue a separate
event for the same write.

A dot is `{namespace, point_bits, positive_height}`. A point is an exact binary
fraction with trailing zero bits removed. Cell paths retain every bit. Use
`Clock.seen?/2` for allocation and `DITCSet.contains?/2` for genuine writes of
the queried scope. Only the latter can justify a record removal. Reconciliation
uses the two original histories and rejects conflicting live bindings as
`{:error, :binding_conflict}`. Once a payload has been removed, detecting a
conflicting historical binding requires external evidence.

### Choosing a history

The default `:exact` stores each new dot explicitly. With `:sparse`, PUT
compacts the actual local event footprint into a dyadic tree of prefixes and
disjoint height runs. Both modes are exact for issued witnesses and can mix.
Union coalesces adjacent runs and drops explicit dots covered by trusted
regions. Existing compact contexts stay compact. No global log answers
membership. No promotion follows from the height of a bare dot.

Contiguous histories often shrink. Deep isolated writes and many gaps can cost
more. With unrestricted replay, even an empty record may need space linear in
its write history. Keep the removal evidence until an external protocol proves
that older writes cannot return.

## Commit and recover a lost reply

Elixir values are copyable. Reusing a saved writer can allocate the same witness
twice. The pure API leaves fencing to you. `DITCSet.Commit` supplies the
decision transitions and `DITCSet.Adapter` defines the storage boundary. This
example simulates the inside of one adapter with a single authoritative state.
Assume the decision survives but the response is lost.

```elixir
alias DITCSet.Commit
scope = {"pool", "workers", "1"}
{:ok, state, revision} = Commit.new("pool", "server")
{:ok, empty} = Commit.read(state, scope)
command = {:put, revision, DITCSet.blind(empty), "8", :exact}
{:ok, proposal} = Commit.propose(state, "server", "request-1", command)
{:ok, saved, _lost_reply} = Commit.decide(state, proposal)

{:ok, recovered, receipt} = Commit.recover(saved, scope, "server", "request-1")
{:ok, retry} = Commit.propose(recovered, "server", "request-1", command)
{:ok, ^recovered, ^receipt} = Commit.decide(recovered, retry)
{:ok, record} = Commit.read(recovered, scope)
{live, _} = DITCSet.get(record)
["8"] = Map.values(live)
:ok
```

A production adapter must provide the following guarantees.

1. Authenticate callers and authorize the exact operation. Protect the full
   stamp, namespace, holder, lineage generations, active revisions, records,
   request bindings and recoverable outcomes. Never accept a caller-created
   struct as evidence. Treat proposals and calculated successors as private.
1. At the linearization point, check independently surviving freshness evidence.
   Run `Commit.decide/2` against the latest state, atomically consuming every
   input revision and storing all successors and the operation. Serialize
   `Commit.sync/2` and recovery in the same domain. A fork creates both children
   together. A join consumes both inputs. A transfer preserves the complete
   stamp and changes holder. Publish tokens, deltas, handoffs and
   acknowledgements only after the decision is durable.
1. Route retries through the same request table. The model retains entries
   indefinitely by record scope or namespace ownership domain, authenticated
   caller and request ID. The caller is the authorized writer principal for
   writer commands. Include client identity in the request ID when multiplexing
   clients. A PUT retry can use a newer revision. Its token, payload and mode
   must match exactly. A receipt includes the original effect and successor
   references. Replaying it grants no new rights. Independent tables cannot
   deduplicate across partitions.
1. Discard only a provably private uncommitted attempt. Recover a committed
   write or clear by joining its original delta. An explicit `{:void, revision}`
   advances the writer permanently without a record write. Missing evidence
   means `:indeterminate`. Block issuance under affected authority until its
   outcome is known. If every copy including the independent fence rolls back
   together, this model cannot detect it.

An adapter can serialize only overlapping decisions. Protect the keys from
`DITCSet.Adapter.conflict_keys/1` and all new revisions in the same transaction.
Record sync and recovery share the corresponding keys. Revisions are opaque
references. Their numbers do not define a namespace-wide order.

Replaying a delta is idempotent. Recognizing a client request is an
optional service guarantee. The reference log keeps every decision.
It links matching read contexts to earlier decisions and
retains the issued dot or sparse footprint. Retry and recovery reconstruct
the original effect even if the record has since changed. See the
[ownership guide](guides/ownership.md) for the retention and copying costs.

The deterministic test adapter simulates crash points and a surviving copy. The
library supplies no storage, authentication, consensus, network service or
Byzantine protection.

## Exchange

`DITCSet.Codec.encode/1` returns `{:ok, bytes}` for a trusted record, delta or
token within limits. `decode(bytes, expected_scope, purpose, verifier)` returns
`{:ok, value}` or `{:error, reason}`. The verifier must return `:ok` for those
exact bytes, scope and purpose (`:record`, `:delta` or `:token`). Bind them in
an authenticated envelope. The issuer must attest to complete delivery
semantics, authorized contexts, immutable bindings and the true pre-event
evidence behind any compact coverage. Structural checks alone establish none of
that. Writable authority has no wire encoding here.

- **Paper v1** uses version and kind octets (1 for records and deltas, 2 for
  tokens), three length-prefixed scope fields, counted sorted dots and, for kind
  1, counted sorted dot/payload pairs. Integers use minimal unsigned base 128,
  low group first. Points use significant bit count and MSB-first bits padded on
  the right with zeros. Sort by numeric point then height.
- **Library v2** retains the v1 layout with version 2 and inserts a nonempty
  region just before the explicit cloud count. In preorder, byte 1 introduces
  two children. Byte 0 introduces a prefix height, run count and inclusive
  low/high pairs. Runs must be sorted, separated and above the prefix. Equal
  sibling leaves collapse. Covered cloud dots are forbidden. A region never
  expands into presumed issued writes.
- **Library v3** factors shared runs into branches when v2 would exceed the
  combined region entry limit. Older readers reject version 3. Check peer
  support and preflight the complete result before promising exchange. See
  the [wire guide](guides/wire_formats.md) for the layout and fallback.
- **Library v4** uses the factored layout only when v2 fits the entry
  budget but its complete packet exceeds 1 MiB. At exactly 1 MiB the
  encoder keeps v2. This choice includes the scope, cloud and payloads.
  Existing canonical v1, v2 and v3 packets keep their original bytes.
- **Library v5** uses a gap and a length for each run when v2 meets its
  structural and work limits but exceeds 1 MiB and v4 cannot fit. All
  previously supported packets keep their bytes. Check peer support
  before relying on the new fallback.
- **Limits** are 1 MiB per packet, 128 octets per unsigned integer, 512 point
  bits or branch levels, 16,384 entries per collection and 16,384 total region
  nodes plus runs. Each collection's count times the maximum lookup cost
  must fit 2,000,000. Oversize data returns
  `{:error, :limit}`. The pure in-memory calculus has no fixed grid or machine
  counter limit.

## Guides

- [How a clock event becomes a record version](guides/causality.md)
- [Transferring writers and recovering a decision](guides/ownership.md)
- [Wire formats and trust boundaries](guides/wire_formats.md)
- [Measuring sparse and explicit histories](guides/performance.md)
- [Conformance and review evidence](CONFORMANCE.md)

## Testing

The development toolchain is pinned in `.tool-versions`. CI covers Elixir 1.17
through 1.20 on compatible Erlang/OTP releases, including OTP 27, 28 and 29 for
Elixir 1.20.

```sh
mix deps.get --check-locked
mix test
mix test --include extended --warnings-as-errors
mix docs --warnings-as-errors
```

Open `doc/index.html` for the API reference. Run `mix ci.check` for the build
and static checks or `mix precommit` to include the extended suite and clean
consumer checks. Both aliases use Just.

See the [changelog](CHANGELOG.md) and [distribution guide](DISTRIBUTION.md) for
the current release status.

## License and citation

Copyright 2026 Randy Thompson. This implementation is licensed under the
[Apache License, Version 2.0](https://www.apache.org/licenses/LICENSE-2.0).
The package includes the full text in `LICENSE`.

To cite the construction, see Randy Thompson,
[Dotted Interval Tree Clock Sets](https://github.com/beardedeagle/ditcs),
18 December 2026. The paper is licensed separately under
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
The package includes citation metadata in `CITATION.cff`.
