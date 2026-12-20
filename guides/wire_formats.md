# Wire formats and trust boundaries

Encode with `DITCSet.Codec.encode/1`. The result contains data only. Supply
the expected scope, intended purpose and an application verifier when
calling `DITCSet.Codec.decode/4`. Never recover a writer from a data packet.

## Worked v1 packet

For scope `{"n", "k", "i"}`, write payload `"8"` at point zero and height
one. The packet consists of these bytes in order.

| Hex bytes | Meaning |
| --- | --- |
| `01 01` | Version one, record or delta |
| `01 6e 01 6b 01 69` | Length-prefixed namespace, key and incarnation |
| `01 00 01` | One context dot, zero significant bits, height one |
| `01 00 01 01 38` | One binding, same dot and a one-byte payload |

A clear covering the write replaces the last row with `00`. A token uses
kind `02` and omits that row. Retain all context entries after clearing.

Lengths, counts and heights are minimal unsigned base-128 integers. The
least significant group comes first. A nonzero point ends in a significant
one bit followed by zero padding to the next byte. For example the dot
body for one quarter at height two is `02 40 02`. Compare points by their
numeric values before comparing heights.

## Compact packets

Version two adds a region before the explicit dots. A branch uses tag one
followed by the left and right subtrees. A leaf uses tag zero, a prefix
height, a count and that many low/high pairs. The pairs are inclusive,
strictly separated and above the prefix. Equal sibling leaves collapse.
Keep live dots even when the region covers them.

Never synthesize a write at every height inside a run. A single fill can
span thousands of heights. The region answers membership questions about
genuine writes in this scope.

### Factoring an expanded branch

A repeated prefix can cover many separated intervals of the opposite
child. An absolute pair stores both effective children relative to
the same outside ancestors. This avoids copying the complement into
every sibling. A later edit can split a sibling while keeping both
children. Ordinary factoring instead lifts the intersection and
subtracts it from each side. A complete prefix that contains the
opposite cover permits one descending scan for the gaps. Equal
sibling leaves still fail canonical validation.

A split tip can hold its common runs together when both residual
leaves have zero prefixes and the sibling is a complete prefix.
A branching residual with a positive prefix can change which runs
lift on decode. Such a shape uses ordinary factoring. V2 emits the
effective children. V3 and v4 require disjoint labels, so encoding
can perform the full factoring work.

A spatial mask can carry one partial height. Mixed residuals can
carry a locally derived range for disjointness checks. Neither
summary adds a field to the wire. Validation, byte sizing and
emission use the represented coverage and retain the logical work
charges. The verifier still sees the original packet.

## Validate the envelope

The verifier must bind the exact packet, purpose and scope to a trusted
issuer. A signed but incomplete record can still assert a false removal.
The issuer must vouch for the complete context, payload bindings and any
promoted coverage. Reject a token used as a record, or a record passed off
as an authorized client read.

The decoder limits each packet to 1 MiB, integer encodings to 128 octets,
and points and tree depth to 512 bits or levels. Each collection has at
most 16,384 entries. Nodes and runs together have the same ceiling. The
largest leaf cost times each collection count cannot exceed 2,000,000.
Limit concurrent decodes at the application boundary as well.

## Shared runs in v3

A shallow history with many gaps can be common to many fine cells. In
memory, store each interval at the highest node where it covers the
entire cell. Subtract that coverage from the children. For example,
children covering 5 through 9 and 6 through 10 share 6 through 9. Their
residuals are 5 and 10. Point lookup tests the covers along one path.

The encoder selects v1 for a cloud alone. For a region it counts expanded
nodes and runs by tracking adjacent endpoints along the path before
emitting any expanded runs. A count over 16,384 selects v3. Otherwise
the encoder tries v2 first, including the complete packet size. The
decoder accepts canonical v1, v2 and v3 unchanged.

V3 uses version octet 3 and keeps the v2 header, cloud, bindings, leaf
tag 0 and branch tag 1. A new branch tag 2 carries a nonempty cover in
the leaf format without its tag, then left and right subtrees. Tag 1
carries no cover. A branch requires at least one nonempty child. The
immediate child covers must have empty intersection. No cover may overlap
an ancestor. A v3 encoding of a v2-sized region is noncanonical.

The decoder keeps the factored form. Every node and run consumes one
region entry. Per collection the v2 lookup cost is maximum depth plus
run count plus one along a single path. V3 also charges one plus the
run count for every covered branch on that path. Separately, v3
ancestor overlap validation has a 2,000,000 work budget. Each node pays
its run count plus one times the sum of one plus the bit length of each
covered ancestor's run count. Lookup uses binary search. These checks
precede the corresponding probes. No decoder enumerates covered heights.

## Byte fallback in v4

V4 changes the version octet to 4 and uses the v3 body. It requires an
expanded v2 region of at most 16,384 entries and a whole v2 packet of
**more than** 1,048,576 bytes. At equality v2 wins. The encoder tests the
length of bounded v2 iodata, including kind, scope lengths, cloud, binding
count, dots, payload lengths and values. Only byte overflow can select v4.
It checks the factored entries, work and bytes separately. A token and a
record with identical history can therefore use different versions.

On decode, subtract the actual factored region length from the received
length. Add the exact projected v2 tree length. Each branch adds one
tag byte. Each leaf adds its tag, the integer widths of its prefix and
run count, and both endpoint widths for each residual run. Start with a
one-byte zero prefix. A run beginning at one replaces that prefix with
its high endpoint. For adjacent intervals remove both touching endpoint
widths and one counted run. Track those endpoints along one path. This
also handles a descendant bridging two ancestors. No expanded tree is
allocated. Each represented interval is processed once per projection,
with integer widths bounded by 128 octets.

A v4 reader checks the same branch invariants and per-collection probe
budget as v3. The separate ancestor budget also pays one unit per
represented node and run and one per factored region byte for the size
proof. A relabelled v3 exceeds the permitted projection. A factored body
whose v2 version fits is noncanonical. The application verifier receives
the exact original bytes only after structural validation.

## Gap and length pairs in v5

Version 5 retains the expanded v2 cells and changes how each leaf
encodes its runs. Set the previous endpoint to the prefix. Encode the
number of missing heights and the number of covered heights in each
run. For an inclusive run from low to high, those numbers are
`low - previous - 1` and `high - low + 1`. Advance the previous
endpoint to high. With prefix 3, runs 130 through 131 and 133 alone
give the pairs (126, 2) and (1, 1).

Use two positive minimal unsigned integers per pair. Reject zero gaps,
zero lengths and reconstructed endpoints beyond the 128-octet limit.
The v2 depth, entry, collection and lookup budgets apply. A leaf
can have zero runs. Branch tag 2 remains exclusive to v3 and v4.

V5 is the last fallback. It requires an otherwise eligible v2 packet
larger than 1 MiB and a v4 representation that fails a size or work
limit. Even a shorter v5 packet is noncanonical when v4 fits. Readers
check the full packet and both earlier choices before authentication.
The encoder retains every previously supported byte sequence.

For example, a depth-127 left spine can end at a leaf containing
the even heights 2 through 254. Give each right sibling a prefix
ending at 255 through 381, deepest first. Expanding uses 382 entries.
Lifting every even height punches holes in every right sibling and
raises the count to 16,511. With one-byte scope fields and one live
1,047,541-byte value at point zero and height 254, v2 needs 1,048,577
bytes. Each even height takes two bytes in v5. The record fits in
1,048,449 bytes and its read token still uses v2.

## When a whole record does not fit

A successful local sync makes no packet-size promise. An older peer
rejects an unknown version with `{:error, :version}`. Check peer support outside
the packet. For a service that promises full exchange, run the following
inside its private conditional transaction before persisting a decision.

```elixir
with {:ok, next, receipt} <- DITCSet.Commit.decide(state, proposal),
     {:ok, record} <- DITCSet.Commit.read(next, scope),
     {:ok, _} <- DITCSet.Codec.encode(record),
     {:ok, _} <- DITCSet.Codec.encode(DITCSet.context(record)),
     {:ok, _} <- DITCSet.Codec.encode(receipt.effect) do
  {:ok, next, receipt}
end
```

This example covers new PUT and clear decisions. On a limit error keep
the predecessor and report the failure before commitment. A service
promising delta delivery instead must retain and replay complete,
individually supported and authenticated deltas. Never undo a committed
advance on a delivery failure. Never split the live map while attaching
the full history to every part.

## Validation and retention

Factored validation carries the disjoint ancestor intervals down each
path. Consecutive sorted entries at one point can reuse the same
coverage lookup. Both changes preserve the full logical work charge.
A prefix in both siblings is shared coverage and cannot be encoded as
two separate residuals. A compact input can still produce many
normalized residual runs when repeated coverage factors out of leaves.

The decoder checks the complete dot ordering, canonical points, heights
and exclusion from the region before building the cloud index. It groups
validated nonzero points by height. Canonical bitstrings sort in dyadic
order. The next bit partitions a sorted group, with implicit zero
bits after a canonical endpoint. A singleton stays inline. Two
distinct points need only one whole-coordinate comparison before
their first different bit is located. The origin needs only the
primary set. Entry limits and conceptual work charges still apply.

A retained field of 65 through 4,096 bytes is copied when its backing
binary is at least 65,536 bytes and at least sixteen times the field
length. Larger fields can still retain the transport. The verifier sees
the original packet. The threshold affects memory ownership only.
