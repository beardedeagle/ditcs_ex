# DITCSet conformance and measurements

DITCSet implements the 18 December 2026 construction. A record accounts
for writes to one namespace, key and incarnation. An allocator records
events. Only a verified read of that record authorizes a removal. The
default is explicit history. Sparse history uses the same witnesses and
preserves the same answers for genuine writes, including future writes
tested against earlier reads.

## Paper coverage

Files below are under `lib/ditc_set/` and `test/` unless specified.

| Sections | Code and claim | Executable checks |
| --- | --- | --- |
| 1–2, 9–13 | `lib/ditc_set.ex` keeps the complete scope and history separate from writer allocation. GET, PUT, observed clear, sync and replay preserve live bindings. | `register_test.exs`, `register_batch_test.exs`, `differential_test.exs` and `readme_test.exs` |
| 3–8 | `tree.ex` and `clock.ex` normalize identities and events, partition rights, join, peek and receive. Diff starts after receive. Fill precedes grow. | `clock_test.exs`, `allocation_test.exs`, `review_test.exs` and the common refinement in `support/oracle.ex` |
| 14 | A shared history cannot recover private predecessors or assign sibling positions. | Both examples in `counterexample_test.exs` |
| 15–19 | `history.ex`, `region.ex`, `blocks.ex` and `positions.ex` store justified ranges and explicit exceptions. Frozen histories exclude later issuance. | `sparse_test.exs`, `region_batch_test.exs`, `sibling_batch_test.exs`, `factored_test.exs`, `exchange_regression_test.exs`, `independent_test.exs` and archived packets in `differential_test.exs` |
| 20 | `codec.ex` implements canonical v1 and versioned compact extensions. Authentication belongs to the envelope verifier. | `codec_test.exs`, `codec_index_test.exs`, `codec_property_test.exs`, `gap_codec_test.exs`, `factored_test.exs`, `independent_test.exs` and `scripts/check_wire.exs` |
| 21–22 | `commit.ex`, `adapter.ex`, `requests.ex`, `image.ex`, `inputs.ex`, `dependencies.ex`, `lineage.ex`, `authority.ex` and `ownership.ex` protect decisions, fencing and recovery evidence. | `commit_test.exs`, `decision_test.exs`, `closure_test.exs`, `review_test.exs`, `independent_test.exs`, `lagged_read_test.exs`, `integrated_test.exs` and `support/fault_adapter.ex` |
| 23–24 | Research examples only. No summary participates in a production decision. | `experiment_test.exs` |
| 25 | Every cleared subset of five independent writes can be distinguished by replay. | All 32 masks in `differential_test.exs` |
| 26–27 | Finite native checks compare to independent clocks, operation IDs and add/remove sets. | 9,866 seven-step paths in `allocation_test.exs`, 357 orders and 70,142 history pairs in `kernel_test.exs`, 96 seeds × 96 steps in `differential_test.exs` |
| 29.1–29.3 | Same-writer siblings, partial delivery across keys and clear before arrival | `register_test.exs` |
| 29.4–29.5 | Lost reply, recognized retries, stale parent and handoffs | `commit_test.exs` |
| 28, 30–31 | Background, sources and reproducibility | The paper and the commands below |

The generated traces include subdivision, anonymous receive, joins, stale
reads and duplicate packets. They compare assignments and membership on
both keys against operation IDs, including after further issuance. They
check associativity, commutativity and idempotence. The footprint oracle
refines ownership and both height trees independently, compares the full
range multiset and computes the leftmost witness separately. These finite
tests do not prove the unbounded calculus or verify external storage.

## Implementation bounds

All costs below include persistent updates to affected paths. Charge
binary and integer comparison, hashing, copying and arithmetic at their
actual widths. A detached equality test can read the entire input.
Returning a shared map in one process is cheap. Enumerating or sending
it pays for the keys, values and structure.

### Clocks and ownership

Fill precedes grow. Growth minimizes expansion, then descent and picks
the right branch on ties. Receive merges before taking the before-image.
Order compares heights directly. Merge and order bound whole-subtree
comparisons. Unequal roots or unequal scalar children already prove
inequality, leaving the comparison budget for deeper subtrees. Hidden
differences may still require a full walk. The structural work is
linear in aligned nodes visited. Diff visits owned branches and emits
the entire public footprint. At depth d, a comb can emit d(d+1)/2 path
bits. Internal exact issuance and void need only the leftmost witness.

Deep unary identities use a binary heap index. After the first event
the only owned cell is uniform and meets its sibling's minimum. Until
a history or rights change, grow can only increment that cell. The
writer retains the exact path, endpoint, base tree and current height.
Peek and other full observations pay for materialization. Sparse PUT
constructs a region bottom-up while preserving the first changed
endpoint before lifting. This takes linear structural work on the
aligned comb. Explicit event output still includes all path bits.

Revision numbers pair the generation with the first owned cell.
Nested forks and wide transfers can retain the producer and branch
in the image, sharing a prefix across successive decisions. The running revision
keys and the complete sequence of returned numbers can still contain Θ(d²) bits.
Restoration must produce those exact numbers, including wide integer
arithmetic. Neither term identity nor a copied stamp fences a writer.

### Records and ranges

Fresh writes apply the observed clear and the genuine new addition to
the current materialization. The client delta includes just the read
and write. A winning decision checks the current materialization again.
An already accounted dot takes the normal sync path, including payload
checks and removal. Recovery always reconciles the original effect.

Sync decides survivors using the opposite original history. A single
height can cover many points. The height and point index narrows the
candidates, then primary evidence decides each removal. At the origin,
use the primary set directly. General filtering can visit both live
maps and clouds. Deep batches cache inherited indexes along visited
paths and resolve each distinct point once. Up to eight cloud entries
or two levels of pruning can use direct probes. Charge for the sum of
path lengths, indexed interval insertions, searches and actual hits.
Equal histories can have different live domains.

For multiple heights, sum each inclusive width times one plus its
cell depth before expanding any span. Above a quarter of the opposing
live or cloud count, use general filtering. The budget bounds the
planned probes. Index traversal, candidate verification, cloud entries
and output updates cost extra. Check even the implicit origin and
compressed leaves against the primary data. For exact clears, a missing
small-side difference can be computed on that side after selection.
A packet with no live entries has removed its whole explicit cloud.
Reuse the complete dot list already read for filtering. A hint never
establishes which values survive.

A run directory splits by the highest differing lower-endpoint bit.
A leaf holds at most 128 intervals. A bounded edit copies a leaf and its
directory path. A bridge pays for all consumed runs. A lookup traverses
D directory branches and uses binary search within a leaf. D is bounded
by endpoint bit width. Geometrically spaced endpoints can make D linear
in the number of chunks. Full construction, detached comparison and
ordered scans can read every run.

A small delivery can edit a directory directly, pricing wide bridges
against the original endpoints. If the budget runs out, the bulk path
uses both original inputs. When siblings have already been normalized,
a new shared height must occur in each input. A small input bounds the
search, then both actual child covers must contain the height before
promotion. Collecting and sorting k intervals costs O(k log k) comparisons
plus tree visits. Broad intersections remain output sensitive.

General union subtracts only opposite inherited coverage. Coalescing
the inherited labels once per path allows both children to share a
complete cover. Complementary intervals can mask a whole descendant
without scanning both sets of runs per cell. Genuine gaps still cost
searches and any necessary residual output. Sibling factoring must
include common prefixes. Coverage of a cell's left endpoint alone
cannot authorize a no-op.

After fragmented writers rejoin, issuance of a fresh root height
changes only the top cover. It cannot overlap prior event footprints.
The same reasoning applies when rebuilding a verified chain of additions.
A receiver can reuse a partial layer outside the incoming intervals.
For mixed residuals a locally derived lower and upper height bound
can exclude a disjoint incoming root. A possible hit still requires
the exact children. For f alternating cells, bounded root runs and n
disjoint adjacent deliveries, construction and receipt take O(f + n)
structural work. The unrestricted fallback can visit every cell.

The stale read shortcut requires both containment and exclusion of
every survivor. A cloud-free prefix ending below the live minimum
on the same path suffices, even with missing intermediate siblings.
Explicit inputs instead require individual accounted and live key
checks. The [performance guide](guides/performance.md) gives the
maintenance and fallback costs.

An explicit removal hint permits direct deletion only after checking
cardinality, membership, uniqueness and absence from the live map.
A small sorted list costs at most 32 entries. A persistent set can
survive crossings of the three-fifths threshold. That saves repeated
reconstruction at the cost of retaining up to one entry per removal.
See [performance](guides/performance.md) for the exact selection rules.

### Canonical exchange

Encoding sorts explicit dots and bindings. Compact profiles price the
hypothetical expanded representation. Only entry overflow permits v3.
Only whole-packet byte overflow of an otherwise eligible v2 permits v4.
If v4 also exceeds a limit, v5 can use gap and length pairs in the
expanded tree. A v5 reader checks both earlier profiles first.
Version, kind, scope, integer and path canonicality, sibling and ancestor
coverage, entry order, membership, lengths and trailing data are checked
before the verifier receives the original bytes, scope and purpose.
The cloud index groups validated points by height. Each group is
already ordered. Bisection reads only the next bit at a split,
including implicit zeroes. Across a group the probes are bounded by
the supplied coordinate widths plus the output trie. Charge sorting,
whole comparisons, map updates and wire bytes separately.

The 1,048,576-byte, 16,384-entry, 512-depth, 128-group and 2,000,000-work
limits and their separate charges apply even when a lookup is cheaper.
A late reject can cost a legal prefix. An expanded spine of depth d
with k separated tip heights stores O(d + k) column entries when
prefixes cover the tip. Both combination orders, detached copies,
membership, tip and sibling edits and v2 exchange can use this form.
Full disjoint factoring can still require Θ(dk) residual placements.
See [wire formats](guides/wire_formats.md) for the profile rules.

### Decisions and snapshots

Each request preserves the authenticated caller, scoped ID and command
identity. A PUT retry may use another active revision. It must repeat
the context, payload and mode. Repeated reads can share immutable input
evidence. A joined history supplying the next read is separate from
the effect of each command. A repeated receive can reference an earlier
identical anonymous input. The original supplier must remain available.

A complete sparse prefix can use a direct receipt containing the two
endpoints, actual witness, payload and revision. Its identity includes
the scoped key, caller and request ID. No covered height is converted
to an inferred witness.

A one-behind series can start again from an actual nonempty base.
Linking each read to an earlier input plus a genuine addition needs
full equality. Charge each independently supplied base and every
comparison at its full width. Alternating unrelated large reads can
still require quadratic total space. An unchanged receive preserves
the shared event value and spends the revision. Both restore modes
validate the entire active cut against the retained decisions.
Only the ordinary joined checkpoints can stay cold.

A verified exact path retains immutable input roots at triangular
depths. Clearing the record does not erase the verified path. Each
independent read needs O(√n) additions on an n-step chain. Across n
reads this bounds reconstruction by O(n√n) persistent updates plus
the actual outputs. Sending the results separately can transmit
Θ(n²) dots. Detached or ineligible inputs can still require walking
every supplier. Absorption needs an exact match to the proven effect.
A stale materialization requires reconciliation. Absent evidence
never establishes a void.

Direct retry performs one protected lookup. A staged retry checks again
at decision. Only a protected commit may publish the winner. Persist
the effects, rights, request evidence and independent freshness fence
together. Stop issuance if evidence is indeterminate. See the
[ownership guide](guides/ownership.md) for the local image migration,
authority and failure assumptions.

## Integrated measurements against the 98-file source

The 100-file build includes the authority validator and its integrated
tests. The comparison uses an Apple M5 Max, macOS 27.3, Elixir 1.20.5,
OTP 29.2 and two schedulers. Each time below is the median of eight VM
medians, in microseconds. Each pair uses fresh sequential VMs with
alternating build order. The structural probes are separate from the
timed calls. The numbers do not include storage or authentication.

| Operation | Reference µs | Current µs | Independent observation |
| --- | ---: | ---: | --- |
| Restore a predecoded seed | 0.21 | 0.29 | Spent and overlapping owners rejected in 0/4 → 4/4 cases across both restore modes |
| Encode a projection after 1,024 unchanged receives, 256 leaves | 7,515.75 | 1,107.13 | At 2,048 owners and 2,048 leaves the incremental image takes 25,774,034 → 466,944 bytes |
| Encode 4,096 alternating forks and transfers | 5,633.13 | 3,287.13 | 6,356,484 → 901,899 image bytes |
| Restart after 1,024 one-behind writes with a current read at write 2 | 35,862.54 | 1,386.46 | 9,496,447 → 212,733 image bytes |
| Recover 1,024 independent receipts after a clear, cold | 62,480.88 | 3,051.71 | 507,528 → 0 general steps, with 15,809 context visits on the verified path |
| Apply 1,024 root clears to 1,024 cells at two residual heights | 91,559.19 | 231.46 | Live inputs take 57,745,575 → 72,698 reductions on the independent probe |
| Combine a split tip at depth 511 | 3,466.00 | 15.38 | 283,677 → 4,674 shared words after decoding the same 6,413 bytes |
| Apply 1,024 stale sparse PUTs after removing the second sibling | 9,983.42 | 545.56 | At 2,048 PUTs the split count falls from 2,102,272 to 592 |
| Apply 1,024 stale exact PUTs with 1,024 supplied keys | 33,683.77 | 54,886.10 | At 1,024 PUTs the split count falls from 525,824 to 560 |

The long sequences and deepest restart cases use one observation
per VM. The sparse PUT sequence and tip operations use eleven. These
rows do not support tail estimates. The seed and protected retry
measurements use 101 observations. Repeat the entire series with
reversed build order and with identical builds to assess variation.

### Costs outside the measured operation

Restoring the complete cut requires additional work. At 1,024 owners
and 256 leaves, projection itself costs 0.08 → 95.04 µs. Full restart
including ETF decoding costs 4.03 → 5.54 ms. At depth 4,096, full
restart takes 60.18 → 124.72 ms and allocates 9.73 → 16.07 million
words. A separate repeated-receive case includes all decisions used
to create two fragmented 1,024-leaf inputs. Checking those decisions
contributes to a predecoded load of 0.22 → 12.78 ms. The old count
and path checks alone admit contradictory rights. A fresh local
snapshot still needs an independent fence.

For the interrupted read, issuing the full sequence costs
5.39 → 6.09 ms and predecoded load costs 0.38 → 1.46 ms. The
protected midpoint retry takes 22.52 → 25.17 µs with p95
27.27 → 31.85 µs. The full restart row includes the saving on
decoding the smaller image. For the cleared chain, full restart
takes 0.63 → 0.88 ms. Protected midpoint retry takes
39.73 → 11.85 µs with p95 51.00 → 17.90 µs. With warm checkpoints
the independent sweep takes 41.88 → 2.82 ms. Each lookup starts
from the same authority. The timer excludes transmission of the
results.

The verification index retains the request map and persistent roots.
A flat copy of a running chain can serialize Θ(n√n) dot occurrences
even though the durable projection omits those roots. For 2,048
alternating PUT and clear operations the raw state grows from
233,533 to 832,424 bytes. For alternating blind and resolving PUTs
it grows from 382,251 to 1,453,990 bytes. These copies lose sharing.
On the 1,024-step resolving load the sampled lazy process peak grows
from 973,624 to 1,804,088 bytes. The VM resident set for that case
changes from 89,243,648 to 88,653,824 bytes. Neither number measures
the on-disk projection.

The split-tip encode and decode take 18,637.90 → 247.10 µs and
2,794.33 → 163.71 µs. Issuing and merging the depth-64 example directly
gives 4,830 → 609 shared words after editing, with 600 bytes on the
wire. General overlap and explicit factoring can still require much
more work. The original logical resource limits apply to every layout.

An explicit stale read can be slower when it contains many more
keys than the live map. Inspecting both primary sets for every
supplied key takes 3.08 → 4.26 million reductions across the
1,024-call sequence, even as allocation drops from 2.37 to 2.27
million words. Maintaining an exact live minimum also costs work on
sparse deletions. Removing 1,024 singleton packets in sequence takes
343.88 → 446.42 µs on the focused comparison.

### Repeated operations and memory

With 2,048 alternating writes, exact sync takes 25.10 → 25.42 µs,
sparse sync 38.33 → 38.42 µs and mixed sync 63.96 → 65.73 µs.
The sparse operation allocates 13,073 → 13,083 words. The opposing
removal workload can expose the cost of the minimum lookup. With
64 removals on each side the first survivor is at height 129. The
fixed probe in that historical build missed, and the full operation
took 24.67 → 37.90 µs. The current probe also accounts for how many
bindings were dropped. See the [performance guide](guides/performance.md).

For the mixed-height stream the returned term grows from 11,281 to
16,391 shared words. Temporary allocation over the full sequence falls
from 6,329,343 to 49,154 words. The last two doublings of the cell and
delivery counts each multiply reductions by about two. Independent
recovery after a clear costs 2.34 and 2.52 times the reductions on
doubling from 256 to 512 and then 1,024 calls. Deep transfer restart
shows the opposite pressure from increasing integer widths. Doubling
depth from 2,048 to 4,096 multiplies reductions by 4.62.

Isolated ETF decoding of a running state with 2,048 decisions takes
535 → 2,433 µs for exact clear and 974 → 4,372 µs for exact resolve.
These measurements exclude validation of the active partition,
rebuilding the ledger and the first recovery. The supported restart
uses the projected snapshot, authenticated and fenced by the adapter.

### Comparison denominators

The historical four-workload screen meets 16 of 16 numerical goals
against the 89-file input, with 16 separate rolling cost flags.
The same percentage goals against the 98-file input meet 2 of 16,
with eight cost flags. The six-series comparison meets 43 of 49
goals against the separate pre-third-round reference and 24 of 49
against the 98-file input. All six misses against the earlier
reference are raw state sizes at 512, 1,024 and 2,048 decisions for
alternating clear or resolve. Those size targets allow 10% growth.
Both comparisons retain their full watch lists. Reapplying a large
percentage reduction to an already optimized source sets a different
target. The 92-file control meets 16 of 16 with 15 flags, and
25 of 49 on the six-series screen. The 49-target watch lists contain
145 entries for the early reference, 211 for the 92-file source and
79 for the 98-file source. No score establishes a general performance bound.

Across 531 public cases against the 98-file input, 234 medians are
lower, 290 are higher and seven tie. At least seven pairs agree on a
decrease in 59 cases and an increase in 113. There are 103 time flags
over both 10% and 1 µs, including 92 with at least seven higher pairs.
The workload counts do not represent a deployment mix.

## Historical measurements from 92 to 98 files

Both builds use the same Apple M5 Max, Elixir 1.20.5, OTP 29.2 and
two online schedulers. Arrows run from the 92-file reference to the
98-file comparison build. Each row reports medians of eight fresh VM pairs,
alternating which build runs first. The last column counts pairs
with lower elapsed time. The full public probes cover 531 cases.
Core operations use eleven samples per VM. The lifecycle rows use one
observation per VM and separate repeated measurements for short calls.
These rows do not estimate tail latency. No timers include durable
I/O or network authentication.

Rolling and current reads, anonymous receives and ownership cases
use 1,024 decisions or owners. Rolling write i omits write i−1.
Restart includes ETF decoding and lazy authority restoration. The
independent sweeps start each lookup from the same immutable input.
The v2 pipeline includes use and exchange of the result.

| Operation or sequence | Median µs | Reductions | Faster pairs |
| --- | ---: | ---: | ---: |
| Fragmented sync, 512 cells and runs | 14,465.83 → 32.73 | 8,303,136 → 26,682 | 8 |
| Sparse PUT at depth 512 after rejoin | 2,469.48 → 39.00 | 1,111,363 → 19,772 | 8 |
| 33 stale PUTs | 26.50 → 28.98 | 5,338 → 5,982 | 0 |
| 4,096 stale PUTs | 71,957.83 → 1,595.77 | 9,985,782 → 377,558 | 8 |
| Three points sharing 510 bits | 107.21 → 10.88 | 3,560 → 1,403 | 8 |
| 512 geometric runs, bridge | 3,348.33 → 22.77 | 344,805 → 5,073 | 8 |
| 512 geometric runs, decode | 8,174.52 → 656.48 | 1,615,857 → 56,234 | 8 |
| 1,024 root clears, ascending | 41,984.56 → 185.75 | 36,759,884 → 68,612 | 8 |
| 1,024 root clears, descending | 42,914.12 → 193.81 | 36,760,424 → 69,635 | 8 |
| V2 decode at 512, left | 3,018.23 → 78.44 | 620,152 → 17,141 | 8 |
| V2 combine at 512, right | 10,244.19 → 13.69 | 3,288,033 → 11,813 | 8 |
| V2 pipeline at 512, left | 30,953.96 → 207.19 | 7,137,610 → 62,821 | 8 |
| Rolling reads, issue | 5,656.85 → 6,533.81 | 340,649 → 433,600 | 0 |
| Copied rolling reads, issue | 148,226.12 → 87,744.38 | 944,765 → 870,378 | 8 |
| Rolling reads, restart | 64,317.81 → 1,544.90 | 182,074 → 86,231 | 8 |
| Exact chain, issue | 1,428.06 → 1,821.29 | 173,215 → 218,552 | 0 |
| Exact chain, restart | 665.83 → 1,148.52 | 2,193 → 27,287 | 0 |
| 1,024 independent cold receipts | 59,546.23 → 3,315.13 | 1,645,049 → 183,765 | 8 |
| 1,024 independent warm receipts | 41,525.65 → 3,067.08 | 962,765 → 183,219 | 8 |
| Identical receives, issue | 381.96 → 428.13 | 84,502 → 101,914 | 2 |
| Alternating receives, restart | 33,387.06 → 3,719.96 | 160,900 → 130,282 | 8 |
| Balanced owners, projection | 0.71 → 517.98 | 19 → 12,954 | 0 |
| Balanced owners, restart | 26,218.79 → 4,451.98 | 138,555 → 202,367 | 8 |
| 512 left-cell exact PUTs at depth 512 | 29,019.37 → 272.94 | 14,593,648 → 50,667 | 8 |
| Nested forks, issue | 2,190.21 → 3,037.33 | 151,781 → 183,149 | 0 |
| Nested forks, restart | 1,136.21 → 4,324.33 | 2,614 → 167,636 | 0 |
| Nested forks, next void | 70.33 → 99.71 | 28,039 → 29,113 | 3 |

A full private image and a predecoded load have distinct costs.
The size column includes all serialized decisions and owners.
The load column starts after ETF decoding. Lazy mode defers ordinary
joined checkpoints. Both modes validate references and rebuild the
applicable input anchors and resolving chains.

| 1,024 decisions or owners | Image bytes | Lazy load µs |
| --- | ---: | ---: |
| One behind | 9,496,413 → 212,618 | 7.79 → 1,180.33 |
| Current | 144,781 → 144,868 | 4.88 → 728.54 |
| Identical receives | 1,079,260 → 1,073,084 | 6.92 → 224.92 |
| Alternating receives | 7,420,837 → 1,085,415 | 9.40 → 224.63 |
| Balanced owners | 7,025,343 → 663,367 | 6.67 → 2,762.40 |
| Nested forks | 871,250 → 136,122 | 3.71 → 3,694.83 |

The 512-level rejoin uses 1,025 aligned footprint calls and 512 scalar
inserts in place of 131,840 inserts. Over 4,096 stale PUTs, the number
of live split calls falls from 8,394,750 to 592. At 1,024 remote clears
the receiver uses 1,024 root operations in place of 2,096,128 general
merge calls. The exact cold sweep uses 15,774 context visits and
1,024 receipt constructions. Independently transmitting those complete
contexts would still send a quadratic number of dots.

For one marked cell down a path of depth 256, the ascending sequence
of 256 root clears took 2,434.65 → 54.42 µs. The mask replaces
131,328 recursive merges with 256 root operations and 512 child
inspections. Construction and delivery take O(d + n) structural
work for depth d and n adjacent roots with bounded runs. An explicit
lookup can still walk that path. The one-sided oracle checks 288
schedules through depth 512 with withheld and future writes.

Recovering the latest exact receipt at 1,024 decisions took
0.12 → 0.33 µs. The verified head needs
one removal and one insertion to recover its original input and
effect. The preceding receipt needs 34 context visits. The head
still requires supplier evidence. A detached retry after lazy
restoration took 35.50 → 17.96 µs including
the command comparison.

### Costs on adjacent workloads

The sparse singleton addition control took 467.31 → 539.71 µs.
The hot rolling replay control took 5.75 → 7.83 µs.
On a separate 31-sample protected retry, request 512 of 1,024 took
22.81 → 25.00 µs and 1,590 → 2,395 allocated words. A linked
input needs additions before exact comparison. The next PUT took
6.65 → 7.25 µs. Restoring the rolling image in that comparison took
35,404.08 → 1,146.33 µs and 6,762,384 → 254,114 allocated words.
The validation work took 54,044 → 83,999 reductions.

A copied rolling image used 7,625,209 → 52,922 shared words.
The sampled process peak was 80,900,136 → 1,115,472 bytes.
Whole-VM RSS was 407,306,240 → 105,103,360 bytes. For a lazy
resolving chain, shared words were 85,137 → 113,005.
Peak sampling can miss short allocations. Restoring nested splits
pays for exact wide revisions, owner installation and provenance
checks. The smaller image does not imply a faster restart.

Origin-only survivors require no spatial trie. For disjoint survivors
of two indexed leaves, sum maintenance visits the actual removals.
With four opposing removals per side at 1,024 sparse writes, forward
sync took 27.19 → 25.92 µs and 5,509 → 5,528 reductions.
With a shared live key, the result needs one sum over unique keys.
The zero-removal control took 45.58 → 65.67 µs.
The mixed forward case at four removals took 123.81 → 130.58 µs.
The live index adds work at its first size threshold.

A full peek after a focused event at depth 512 took
0.04 → 16.17 µs. The deferred path has to be materialized.
Issuing 1,024 distinct receives took 427.92 → 930.31 µs.
Hashing and indexing do not save storage on all-distinct histories.

The 92-file comparison meets 16 of 16 numerical objectives. The
89-file comparison meets 16 of 16. Both flag extra work on rolling
receipt operations. The separate older target set meets 49 of 49
thresholds and records 135 increases for review. Applying those same
percentage targets to the 92-file reference gives 32 of 49 and
184 increases. This second diagnostic includes gains already
present in the reference. These comparisons have different
denominators. Use the paired data for the workload of interest.

With 1,024 bindings per side and disjoint exact and sparse
inputs, sync took 23.67 → 36.58 µs for contiguous blocks and
44.17 → 63.75 µs for alternating gaps. The exact input
has no origin sum. Building it for the mixed result visits the live
keys. This adds a linear pass on that path. It keeps later narrow
edits incremental even when the last cloud entry disappears.

The first edit on the left v2 spine at depth 512 allocated
5,326 → 8,362 words. This operation rebuilds the column
links along its path. On the 192-write exchange fixture, encoding
the 64-binding sparse record took
25.79 → 35.60 µs. Decoding the complete
token took 42.04 → 57.46 µs. Converting a
spatial layer to canonical bytes and validating the branches on input
can cost more than retaining expanded branches between calls.

A raw ETF copy of a running authority loses structural sharing.
At 1,024 current exact PUTs the running term takes
188,346 → 588,035 bytes. Decoding it alone took
763.00 → 2,674.50 µs. These figures include
in-memory roots and a repeated ledger binding. They differ from the
projected private image above. The detached roots on this chain can
occupy O(n√n) entries. The independent lookup on a raw copy took
17.73 → 50.15 µs for the last request. Staging and
deciding that same request took 34.38 → 101.19 µs.
A decoded command against the running authority took
17.35 → 18.04 µs to stage and decide. A missing
parent must prevent a successful lookup even at the head.

In an independent repeat of 101 calls per VM, the following p95s
are medians of the eight VM tails. The predecoded cases start with
the projected image. Projection itself visits active sharing groups.

| Operation at 1,024 | Median µs | p95 µs | Allocated words |
| --- | ---: | ---: | ---: |
| Load rolling image | 0.12 → 765.94 | 0.33 → 916.83 | 44 → 147,715 |
| Issue resolving chain | 1,167.85 → 1,436.77 | 1,490.48 → 1,912.92 | 362,372 → 472,712 |
| Restart resolving chain | 295.62 → 859.96 | 444.87 → 951.40 | 78,204 → 201,537 |
| Project balanced owners | 0.04 → 91.65 | 0.04 → 105.73 | 16 → 42,817 |
| Restore nested forks from a predecoded image | 0.08 → 3,164.15 | 0.12 → 3,948.31 | 27 → 896,489 |

The rolling retry measured 29.46 → 32.44 µs
at p95 in the original order and 27.54 → 34.17 µs in reversed order.
With 256 cold records and no deliveries, a predecoded restore
took 0.08 → 2.87 µs. With 64 independent root
deliveries, the same restore and delivery took
688.17 → 34.48 µs. Even untouched records pay for
checking whether their indexes need rebuilding.

For the 92-file comparison, use the accompanying evidence directory
with a fresh output path. The public operations, independent replay,
fixture generation and structural counts run outside this package.

```sh
export ERL_FLAGS="+S 2:2"
out=$(mktemp -d)
python3 -B handoff/tools/compare.py full baseline final "$out/full"
kit=inputs/ditcs-evidence/kit
for op in pair focus memory
do
  python3 -B "$kit/run.py" "$op" "$PWD/final" "$out/$op" \
    --against "$PWD/baseline"
done
python3 -B "$kit/run.py" historical "$PWD/final" "$out/historical"
```

An exit status of 3 with a complete comparison indicates a regression
screen requiring review. Keep every flagged row.

## Historical measurements from 89 to 92 files

On an Apple M5 Max, Elixir 1.20.5 and OTP 29.2 ran with two online
schedulers. Each number is the median of eight VM medians. A pair
used fresh sequential VMs with alternating build order. The timed
work excludes setup, durable I/O and network authentication. The
reference is the standalone 89-file source. The selected column in
this historical table is the 92-file input to the structural comparison.
Only expanded v2 branch
factoring differs in the library. The tables further down have
different baselines.

| Work per sample | Reference µs | Selected µs | Faster pairs | Allocated heap words |
| --- | ---: | ---: | ---: | ---: |
| Decode v2 at depth 48 | 60.67 | 19.00 | 8 | 31,190 → 12,563 |
| Decode v2 at depth 96 | 299.35 | 74.10 | 8 | 113,467 → 39,352 |
| Decode v2 at depth 192 | 1,672.92 | 530.42 | 8 | 546,456 → 250,773 |
| Decode, two lookups and re-encode at 192 | 3,445.60 | 2,801.25 | 7 | 1,363,493 → 1,052,152 |
| Two prefix leaves | 0.25 | 0.27 | 1 | 232 → 232 |
| 1,024 ascending root clears | 71,317.12 | 41,660.58 | 5 | 3,189,737 → 3,189,737 |
| 1,024 descending root clears | 58,741.50 | 45,766.73 | 4 | 3,189,737 → 3,189,737 |
| Encode one-behind image | 24,990.17 | 25,090.06 | 4 | 360 → 360 |
| Encode copied one-behind image | 24,522.50 | 24,477.44 | 6 | 360 → 360 |
| Cold recovery of its request 512 | 14.35 | 15.31 | 0 | 1,582 → 1,582 |
| Warm recovery of its request 512 | 14.33 | 15.08 | 2 | 1,582 → 1,582 |
| Retry request 512 | 22.27 | 23.10 | 3 | 1,590 → 1,590 |
| Next PUT | 6.67 | 6.56 | 3 | 533 → 533 |
| Independent sweep of 512 cold receipts | 15,104.13 | 15,042.33 | 4 | 1,104,782 → 1,104,785 |
| Independent sweep of 512 warm receipts | 10,836.60 | 10,843.83 | 4 | 640,127.5 → 640,130.5 |

Each VM used seven calls for the long sequences, image and v2 cases,
101 for the two leaves, 31 for individual receipt and PUT calls and
three for each sweep. Allocation measurements use a separate call per VM.
The sweep checks the returned witness and value on each call.

At depth 192 the 1,615-byte token took 408,390 → 98,427 reductions.
Decoding took 68.29% less time and 54.11% fewer allocated words.
Decode through re-encoding took 18.70% less time. Both orientations
eliminated 192 cuts and 37,056 subtraction calls. A reverse scan of 36,864
intervals across 384 blocks avoids 76,800 directory visits. Both results occupy
41,127 words counting sharing once. Re-encoding still made 111,938
calls to the block traversal including terminal calls. See
[performance](guides/performance.md) for allocation and output costs.

The median sampled maximum process size on this decode was
602,240 → 602,304 bytes. Whole-VM peak RSS including setup was
86,720,512 → 87,023,616 bytes. Sampling at roughly one millisecond
can miss brief peaks. Allocation counts exclude off-heap backing.
After a forced collection, an isolated ETF copy of the decoded
term used 3,513 median reductions and 42,705 allocated words in
both orientations on both builds.

The other three workloads in that comparison retained their worst
cases. Both arrival orders took 2,096,128 general merge visits.
Each one-behind image still contained 522,753 explicit entries
in independent bases. Copied reads retained 7,625,209 shared words.
Independent cold and warm sweeps at
1,024 decisions made 522,769 and 523,746 supplier calls respectively.

As the number of root clears doubled from 256 through 1,024,
ascending reductions grew by factors of 3.99 and 4.00 on both builds.
One-behind bytes grew by factors of 3.98 and 4.12. From 128 through
512 decisions the cold sweep used 3.16 and 3.49 times as many
reductions per doubling, the warm sweep 2.73 and 3.14.
With each doubling from depth 48 to 192, v2 decode allocations grew
by factors of 3.64 and 4.82 on the reference and 3.13 and 6.37
on the selected build. The final step crosses the 128-run block
boundary. These are measurements on fixed inputs.

The explicit read remains distinct from the joined history. A checkpoint
can save reconstruction without establishing a missing dependency.

### Matched controls and limits of the v2 comparison

The 20 separate batch, decode and replay controls ranged from
7.01% faster to 3.26% slower. They used the original sample counts
and four case orders, each with both build orders. The sparse
single-clear sequence took 328.31 → 337.23 µs. Neither clear nor
sync calls the decoder.

The 512-point decode fell 1.99% in that comparison. With additional
instrumentation the median rose 18.33%. Repeats with 101 calls
per VM gave +2.58% and +12.55% with opposite build orders.
Identical builds measured 450.42 → 506.69 µs. This case takes
the fallback. The extra dispatch and test cost three allocated words
and 17 reductions on the first instrumented run. The repeats did
not establish a consistent latency change.

In the reverse-order check with 101 calls per short lookup, cold
recovery took 14.88 → 14.42 µs. A separate first lookup on the right
spine took 2.33 → 2.85 µs. Its p95 rose 5.40 → 10.58 µs, then fell
14.21 → 4.81 µs with reversed order. Both runs used the same 618
reductions and 2,327 allocated words on each build.

At depth 192 a detached ETF copy occupied 42,697 words on both
builds. Only the three bytes of scope data remained in binary
fields. The two-leaf decoder used one extra reduction and the same
232 allocated words. Individual cold lookup rose 14.35 → 15.31 µs,
with p95 of 22.44 → 21.52 µs. The receipt code is identical.
This recovery p95 uses 31 samples per VM.

Root-clear sequences had large timing swings even with identical
builds. Both versions used 36,759,798 reductions ascending and
36,760,204 descending. They still visit each node on every clear.
The timing differences in those two rows do not establish a gain.

The separate six-series comparison against the historical source
met 49 of 49 thresholds across 328 rows. There were 147 metric
increases on its watch list, including 134 for receipts, eight
for removals, two each for recovery and tails, and one for contexts.
Detached retry of request 637 at 1,024 decisions took
56.27 → 83.90 µs, losing all eight pairs. The two-key sparse
midpoint recovery at 512 used 2,135 → 2,550 reductions. Exact
opposing removal of 256 per side at 1,024 used 14,011 → 23,343
allocated words in either order. Those comparisons span other
changes. They do not isolate expanded branch factoring.

## Batch and index comparison against the 85-file source

The largest gains came from delivering several writes at a time.
For 1,024 writes in pairs, sparse delivery fell from 8.46 ms to
0.35 ms and exact clear from 34.38 ms to 0.60 ms. Neither result
estimates the cost of independent remote root clears.

### Focused comparison

The baseline is the frozen 85-file working source including local
changes. The right side is the 89-file source. Both builds ran on
an Apple M5 Max with Elixir 1.20.5, OTP 29.2 and two online schedulers.
Each series used eight fresh sequential VM pairs, alternating which
build ran first. Each of four case orders ran with both build orders.
The repeat used another eight pairs. A negative change means less time.
Counts in parentheses give faster pairs for that source.

Each VM used three warm-ups, then seven samples per sequence or image,
21 per decode and 31 per lookup. The table reports the median of the
eight VM medians. These samples do not establish tail latency. Setup
and result comparison were outside the timer. Add and clear rows cover
1,024 writes on one half. Cleared replay covers 2,048 separated heights.
The final number in these rows is the packet width. Decode uses 512 runs,
two heights per point and a trivial verifier. The image and midpoint
lookups use 1,024 exact writes with the previous read supplied each time.

| Operation | Median µs | Change | Repeat change |
| --- | ---: | ---: | ---: |
| Sparse add 1 | 463.812 → 552.125 | +19.04% (2/8) | -0.78% (4/8) |
| Sparse clear 1 | 339.938 → 344.229 | +1.26% (4/8) | -0.64% (5/8) |
| Sparse add 2 | 8,464.604 → 351.000 | -95.85% (8/8) | -95.79% (8/8) |
| Sparse clear 2 | 8,434.000 → 282.562 | -96.65% (8/8) | -96.61% (8/8) |
| Sparse add 9 | 2,085.188 → 219.480 | -89.47% (8/8) | -91.95% (8/8) |
| Sparse clear 9 | 1,908.458 → 172.062 | -90.98% (8/8) | -91.14% (8/8) |
| Exact add 1 | 471.437 → 491.791 | +4.32% (4/8) | +2.55% (2/8) |
| Exact clear 1 | 779.062 → 799.083 | +2.57% (2/8) | +0.13% (3/8) |
| Exact add 2 | 348.333 → 347.771 | -0.16% (4/8) | +1.88% (5/8) |
| Exact clear 2 | 34,377.209 → 601.520 | -98.25% (8/8) | -98.33% (8/8) |
| Exact add 9 | 237.708 → 229.438 | -3.48% (5/8) | -2.56% (6/8) |
| Exact clear 9 | 8,336.271 → 488.084 | -94.15% (8/8) | -94.06% (8/8) |
| Cleared replay 8 | 223.479 → 211.938 | -5.16% (6/8) | -5.12% (8/8) |
| Cleared replay 9 | 8,619.521 → 202.250 | -97.65% (8/8) | -97.85% (8/8) |
| Cleared replay 33 | 8,652.312 → 168.708 | -98.05% (8/8) | -98.11% (8/8) |
| Decode, points 2 | 158.688 → 152.583 | -3.85% (5/8) | -7.41% (4/8) |
| Decode, points 512 | 562.938 → 470.084 | -16.49% (6/8) | -17.39% (8/8) |
| Serialize image | 24,092.104 → 24,571.458 | +1.99% (3/8) | +1.51% (3/8) |
| Cold recovery | 14.167 → 14.042 | -0.88% (5/8) | +1.47% (2/8) |
| Warm recovery | 5.750 → 5.604 | -2.54% (4/8) | +4.84% (2/8) |

### Work and scaling

| Complete workload | Baseline reductions | 89-file reductions |
| --- | ---: | ---: |
| 2,048 sparse adds in pairs | 18,128,147 | 169,481 |
| 2,048 sparse clears in pairs | 18,121,890 | 172,295 |
| 2,048 exact adds in pairs | 37,453 | 38,735 |
| 2,048 exact clears in pairs | 16,809,771 | 121,435 |
| 2,048 mixed adds in pairs | 7,508,474 | 230,534 |
| 2,048 mixed clears in pairs | 8,762,351 | 214,201 |
| 4,608 cleared runs replayed at width eight | 137,284 | 137,283 |
| 4,608 cleared runs replayed at width nine | 17,916,756 | 133,699 |
| 2,048 late sibling heights in pairs | 60,923,970 | 1,537,695 |
| 512-point decode | 165,706 | 105,321 |
| Observe at depth 512, three visible differences | 13,214 | 89 |
| Order at depth 512, three visible differences | 6,684 | 64 |

At 2,048 sparse writes in pairs, full batch filters fell from 1,019
to 12. At 2,048 exact clears in pairs, difference calls fell from
1,024 to 16. In separate large-heap controls at 1,024 writes, sparse
pair delivery allocated 80,596 words instead of 4,784,092 and exact
pair clears allocated 132,964 instead of 5,536,742. At width nine,
replaying 4,608 runs needed zero bulk unions in place of 512. Paired
sibling catch-up at 512, 1,024 and 2,048 heights used 455,614,
818,547 and 1,537,695 reductions. These counts depend on the inputs
and directory depths. Hidden divergence at depth 512 still cost over
11,000 reductions to observe in shared and detached controls.

The 8,091-byte point token took 171,157 allocated words to decode,
down from 274,221. A separate decoder series gave a median decrease
of 19.77% for 512 points and 23.47% on repeat. With only two points and
512 runs the same series took 1.41% and 1.16% longer, although the
focused table and both isolated subsets favored the new build. The
two-point case used 49,319 → 49,303 reductions and 62,314 → 62,280
allocated words in large heaps. Closely spaced pairs at depth
512 still pay to construct the full shared path. The earlier point
decode comparison below used a different baseline. These results do
not show that the entire earlier loss has been recovered.

### Controls and limitations

- Sparse singleton additions rose 19.04% in the first series. In pairs
  four through seven, their medians were 590–664 µs on this build
  versus 451–458 µs on the baseline. The full repeat gave −0.78%.
  Two isolated runs gave −0.77% and −2.51%. Work fell from 107,093
  to 105,113 reductions with 106,391 allocated words in both builds.
  Width-eight replay needed no bulk unions. Its isolated medians
  fell 3.90% and 0.61%.
- Exact singleton additions rose 4.32% and 2.55% in the full series.
  The isolated changes were −3.89% and −1.79%. At widths one, two
  and nine, recorded call counts matched. The first two used 35,835
  and 18,550 reductions and 107,479 and 73,391 allocated words on
  both builds in large heaps. With 101 samples per VM, singleton
  additions changed by +0.38% and −0.59% and pairs by −0.47% and
  +0.17%. Two identical baseline builds differed by +0.97% and +1.20%
  on these two cases. The focused losses remain in the table.
- Singleton exact clears rose 2.57% and 0.13%. With 101 samples they
  changed by −1.14% and −0.02%. They used 110,011 → 101,086 reductions
  and 176,901 allocated words in each build. A smaller work count
  does not guarantee a faster call.
- The structural run showed 31.0% more reductions for endpoint trimming,
  7.7% and 8.6% more for blind exact and sparse root PUTs, and 6.3%
  more for mixed replay into a cleared record. Large heaps gave matching
  counts for these cases. The depth-2,048 trim took 2,055 reductions.
  In the 270-case register series the 256 blind root PUTs took 16,244
  and 16,747 and the 128 mixed replays took 13,339 on both builds.
  At 2,048 exact additions in pairs the large-heap run took 37,453
  on both builds. The 256-write sparse clear at width 64 retained a
  small increase from 10,244 to 10,304.
- At depth 176 the v2 encoder used 1.97% more words in the structural
  series. In large heaps it used 196,800 → 196,739 words, with
  162,272 reductions in each build. Its median time rose 4.89%.
  The depth-32 v2 decode median rose 3.25% with 34,430 words in both
  builds. At depth 512, v4 encode and decode took 0.67% and 0.79%
  less time. Empty clouds use the empty set directly.
- Isolating the three image jobs gave +0.14% for encoding, −1.41% for
  cold recovery and −5.32% for warm recovery. The timed encode is just
  `:erlang.term_to_binary/1` on an existing snapshot. Image bytes and
  recovered results matched. The receipt layout and protected decisions
  are unchanged.
- Reusing each read twice took 177,369 image bytes. Submitting the
  previous read at every write took 9,496,413 bytes with either shared
  or copied tokens. The latter schedule retained 522,753 explicit
  entries in 1,023 bases, or (n−1)(n−2)/2 entries for n writes. Copying
  raised the sharing-aware size from 131,357 to 7,625,209 words. Both
  schedules ended with two live siblings. Independent evidence can
  therefore still grow quadratically.
- **Independent root clears in this historical comparison.** A miss at
  the root alone cannot exclude a descendant. In these builds, n syncs
  over f fragmented cells require n(2f−1) general merge calls. At
  n = f = 1,024 both builds made 2,096,128 calls, used 36,852,762
  reductions and returned 6,153 bytes. Ascending and descending
  intermediate states agreed across builds. There is no stream cache.
- The 128-level, 128-leaf merge still exceeds the exchange limit.
  Its inputs encoded in 20,937 and 1,669 bytes. At 2,048 writes,
  alternating exact and sparse writes exceeded the limit on both
  root and half owners. With one exact write per three writes on a
  half owner, the mixed batch encoded in 20,931 bytes. The v2 factoring
  example and repeated ancestry checks also remain expensive.
  Measurements exclude durable I/O, deployment concurrency and
  network authentication.

### Historical acceptance thresholds

The 89-file source met 49 of 49 targets in a separate six-series run
against an older source captured before the third comparison. Its
328 rows used eight pairs per series. The evaluator also flagged 160
increases against that older source. These include 140 receipt metrics,
15 removal metrics, two recovery metrics, two append metrics and one
context metric. For instance, detached retry of request 637 at 1,023
decisions rose from 56.500 to 83.813 µs, losing all eight pairs.
These comparisons span multiple implementation changes. They cannot
isolate the cost of the batch and index changes here.

## Earlier comparison for context

The following tables through “Variation across paired runs” compare
an earlier input to the 85-file source used as the **batch comparison
baseline**.
They describe neither the current build nor a rerun of these workloads
against it. The historical target evaluator uses a still older input.
Do not chain the percentages or compare timings across machines.

The machine was an Apple M5 Max running Elixir 1.20.5 on OTP 29.2 with
two online schedulers. Each arrow runs from baseline to candidate.
The structural studies count work on constructed inputs. Each paired
series uses eight fresh sequential VM pairs. Each order code ran once with
each build first. Of 25 ordered series, 23 had four distinct orders.
The space and proposal series had two effective orders each.
The table gives the median of eight run medians, the median of
their p95s and the percentage change between medians. The timed
rows shown use 21, 101 or 201 observations per VM.
Setup and comparison of outputs are outside the measured call.

A reduction counts VM scheduling work. Native term equality and map
operations can consume time without charging proportional reductions.
Allocated heap words come from separate calls. A flat copy, shared
heap size, off-heap binary and uncompressed serialized image measure
different costs. All timings exclude network, lock waits and durable I/O.
A dash means the probe did not measure that quantity.

### Paired calls and sequences

| Workload | Median µs | Change | p95 µs | Reductions | Allocated words |
| --- | ---: | ---: | ---: | ---: | ---: |
| Second event after 513 extra splits | 444.605 → 85.562 | -80.8% | 463.52 → 99.646 | 27,272 → 28,464 | 25,979 → 23,941 |
| Root PUTs after 256 owners rejoin | 3,789 → 86.188 | -97.7% | 4,309 → 99.501 | 3,106,280 → 29,388 | 969,200 → 49,904 |
| Blind PUTs after 256 owners rejoin | 9,810 → 124.604 | -98.7% | 10,177 → 164.959 | 3,632,034 → 25,982 | 1,246,312 → 53,865 |
| Partial siblings, 1,024 | 946.604 → 599.958 | -36.6% | 1,124 → 649.062 | 288,828 → 307,102 | 421,034 → 407,024 |
| Late root, 1,024 | 930.979 → 591.833 | -36.4% | 1,494 → 885.833 | 242,682 → 259,830 | 385,596 → 367,234 |
| Alternating sparse appends, 2,048 | 389.062 → 647.938 | +66.5% | 439.02 → 700.625 | 175,998 → 154,764 | 411,356 → 410,915 |
| Two-write bursts, 2,048 | 406.729 → 438.5 | +7.8% | 487.688 → 531.896 | 176,336 → 149,494 | 405,617 → 401,581 |
| One reverse promotion, 512 | 43.771 → 2.292 | -94.8% | 49.708 → 5.209 | 23,340 → 728 | 28,404 → 1,955 |
| Sparse singleton fold, 513 | 3,288 → 304.062 | -90.8% | 3,582 → 329.958 | 1,495,678 → 57,068 | 1,222,822 → 56,179 |
| Mixed singleton fold, 513 | 2,339 → 411.104 | -82.4% | 2,482 → 467.083 | 1,012,546 → 70,522 | 885,283 → 80,775 |
| 256 density crossings, 65-byte scope | 101,609 → 2,319 | -97.7% | 122,273 → 3,127 | 9,052,414 → 342,402 | 10,275,629 → 722,186 |
| 1,024 alternating, exact | 12.625 → 12.604 | -0.2% | 19.666 → 19.041 | 167 → 176 | 2,876 → 2,878 |
| 1,024 alternating, sparse | 22.312 → 20.459 | -8.3% | 30.584 → 34.417 | 4,252 → 4,302 | 6,567 → 6,587 |
| 1,024 alternating, mixed | 29.166 → 22.438 | -23.1% | 35.917 → 36.25 | 8,335 → 2,187 | 2,468 → 3,508 |
| Exact, 256 removals, forward | 70.834 → 84.688 | +19.6% | 100.583 → 108.647 | 3,357 → 4,532 | 18,642 → 23,343 |
| Mixed, 64 removals, forward | 162.875 → 156.188 | -4.1% | 205.479 → 184.271 | 30,206 → 30,933 | 20,562 → 20,606 |
| v4 decode, 190 values | 354 → 353.771 | -0.1% | 480.896 → 420.604 | 36,756 → 41,402 | 66,329 → 69,129 |
| Decode 512 points and 512 runs | 413.167 → 915.917 | +121.7% | 460.021 → 1,057 | 83,326 → 165,857 | 187,750 → 274,221 |
| Sparse merged decode, 192 writes | 109.104 → 111.396 | +2.1% | 143.855 → 132.917 | 22,129 → 25,917 | 49,222 → 52,014 |
| Sparse full-state ETF decode, 256, no GC | 227.666 → 26.938 | -88.2% | 244.334 → 32.417 | 337 → 101 | — |
| Warm retry under protection, 512 | 16.459 → 16.48 | +0.1% | 18.771 → 17.625 | 458 → 487 | 318 → 330 |
| Staged plus decision, warm, 512 | 24.646 → 25.188 | +2.2% | 26.688 → 32.688 | 779 → 823 | 514 → 534 |
| New detached decision, 512 | 19.459 → 19.041 | -2.1% | 20.105 → 19.917 | 94 → 108 | 190 → 252 |
| Wide scope eager restore, 512 | 1,636 → 344.542 | -78.9% | 1,991 → 458.438 | 5,640 → 3,856 | 84,115 → 57,149 |
| Lazy restore and eight retries, 512 | 571.229 → 507.021 | -11.2% | 652.395 → 541.979 | 7,543 → 7,796 | 57,553 → 57,701 |
| Eager restore and eight retries, 512 | 527.562 → 527.667 | +0.0% | 586.562 → 577.938 | 7,973 → 8,379 | 56,742 → 56,926 |
| Recovery, last 16 across two keys | 1,318 → 1,173 | -11.0% | 1,352 → 1,252 | 203,050 → 172,997 | 624,116 → 524,007 |

The 227.666 → 26.938 µs row measures only `:erlang.binary_to_term/2`
on a prebuilt full-state binary in Erlang external term format (ETF).
The isolated decode rows in `bench/cost.exs` and `bench/history_cost.exs`
exclude `Commit.restore/2`, replay, storage and the adapter's authority
checks. Decoding even with `:safe` establishes neither authenticity
nor freshness. A fenced restore requires trusted evidence and an
independent current revision.

### Growth and retained data

Clock comparisons limit repeated subtree checks. On a long single
branch, native comparison time can fall even when reductions rise.
Keeping all 1,024 fork successors and their decisions still used 102,960
shared words, down from 1,663,233. The public comb at that depth returns
524,800 path bits in either build.

With 128 inherited masks and 128 narrow leaves, 1,064,896 calls to
cut an interval fell to 128. The output still contained 16,512 runs.
Both encoders returned the resource-limit error for that output.
With just one narrow leaf at the same depth, the merge made one cut.
Reverse insertion at 512, 1,024 and 2,048 runs used 49,964, 102,852
and 205,208 reductions. The last case originally used 15,666,052.
Duplicate delivery used 33,724, 65,548 and
133,147. Ascending delivery at 2,048 took 109,380 reductions, up from
81,053. Ordered directories favor local changes anywhere over the
lowest append cost. Splitting a full tuple also raises tail latency.

A 512-write blind sparse sequence on one half required two freshness
probes per PUT. Mixed one-behind reads used 213,936, 370,327 and
690,780 reductions at 512, 1,024 and 2,048. The baseline took
1,349,077, 5,127,272 and 19,942,434. Single-height updates avoid
scanning unrelated positions. Maintaining the index also costs space
and work on ingestion. In particular, distinct nonzero points can be
expensive to decode. The reverse test for isolated origin heights
allocates temporary probe keys. A general block or a real overlap can
still require a scan. Balanced exact removals also pay to maintain and
check the derived set.

The v3 and v4 depth-512 decode cases reduced ancestor overlap probes
from 131,328 to 512. Both allocated more words to index the path.
For v2 live entries at one repeated point, tree steps fell from 262,144
to 1,024. The depth-192 v2 factoring example still expands 1,615 bytes
into 37,056 residual runs. A surviving 65-byte namespace in a
983,127-byte packet retained 65 backing bytes instead of the full
packet. No resource check depends on those savings.

In the cold 512-request fork sweep, the same 130,305 reconstruction
steps performed zero interval cuts in place of 22,631,168. Reductions
fell from 346,497,488 to 6,516,658. The last doubling still cost
4.04 times as many reductions because each independent recovery walks
its required ancestry. A sweep of 512 unrelated empty clears now
takes zero parent steps. Warming can save materialization work but
cannot authorize a missing parent.

Projecting after every decision across 1,024 distinct keys took 10,047
reductions in total, down from 12,169,578. The uncompressed projections
together **grew** from 531,983,808 to 582,398,400 bytes. Each record
now carries index fields. Persisting every complete image still copies
the growing state. Repeated identical inputs benefit from sharing.
Independent bases, wide public keys and ownership receipts retain
their full information.

| Operation | Reductions | Allocated words |
| --- | ---: | ---: |
| Deep second event, 2,048 | 112,295 → 117,890 | 101,145 → 92,971 |
| 1,024 protected forks | 3,187,010 → 121,696 | 12,143,947 → 496,117 |
| 128 masks, 128 leaves | 16,666,882 → 194,656 | 18,282,954 → 332,487 |
| 2,048 skewed edits | 37,414,468 → 1,127,188 | 45,243,191 → 1,518,355 |
| 2,048 compound edits | 69,396,239 → 1,419,918 | 81,364,563 → 1,913,402 |
| Blind sparse PUTs on one half, 2,048 | 23,622,483 → 301,266 | 19,338,462 → 430,258 |
| Mixed stale reads on one half, 2,048 | 19,942,434 → 690,780 | 29,585,067 → 977,145 |
| Individual exact clears, 2,048 | 1,597,357 → 219,568 | 1,403,855 → 380,404 |
| Mixed live replays on one half, 2,048 | 38,404,181 → 319,294 | 45,929,839 → 290,210 |
| 512 dots at depth 512, sync | 789,845 → 1,113 | 1,311,806 → 92 |
| v2, 512 live dots at one point | 810,356 → 29,932 | 1,379,937 → 78,952 |
| v3, 512 ancestors | 723,622 → 123,293 | 110,649 → 201,139 |
| v4, 512 ancestors | 749,547 → 151,657 | 166,730 → 244,743 |
| v2, 192 factoring levels | 572,847 → 408,451 | 1,116,052 → 546,459 |
| Cold sparse recovery, 2,048 | 31,839,467 → 98,276 | 39,945,027 → 259,816 |
| Sparse warm-up, 2,048 | 34,412,094 → 172,374 | 42,613,308 → 470,936 |

| Persistent image | Uncompressed bytes |
| --- | ---: |
| 1,024 current reads | 144,652 → 144,781 |
| 1,024 paired stale reads | 9,489,142 → 177,369 |
| 1,024 copied inputs | 4,761,514 → 179,229 |
| 1,024 mixed additions | 3,026,762 → 143,304 |
| 1,024 distinct keys | 1,040,772 → 1,139,109 |
| 1,024 voids | 166,261 → 166,294 |
| 1,024 repeated striped receives, incremental | 6,514,685 → 193,677 |
| 2,048 decisions, 2,048-byte namespace | 29,764,116 → 363,181 |

### Where the additional work goes

The favorable cases have small changes relative to the stored history.
For example, after a rejoin the allocator can issue a fresh height
above an uneven record. No earlier binding at any point can be
removed by that height. With arbitrary opposing input the proof fails.
Even one real overlap can force a broader scan. In the mixed case with
256 removals and reversed inputs, the median rose from 171 to 221 µs.
With no removals the reverse mixed control rose from 116 to 153 µs.
For exact histories, carrying a removal set helps repeated edits at
the expense of building and validating it during a broad merge.

Splitting a block and constructing point indexes are visible in tails.
At the 128-run boundary the sparse append p95 rose from 0.459 to
1.396 µs. At 512 runs and 512 distinct points the token included
1,024 dots across two heights. Decoding built both position tries.
That cost more in every pair. An exact cleared record with 192
writes took 49.104 µs to decode, up from 36.896. Narrow queries
against the resulting history can avoid reading unrelated dots.
The v4 value-heavy case also used more reductions and words despite
a nearly unchanged median.

Protected recovery depends on the requested position, knowledge of
the original supplier, copy cost and the current materialization.
With 512 commands a cold direct retry fell from 42.438 to 35.729 µs.
Staging and deciding a cold retry fell from 71.667 to 59.584 µs.
A warm two-phase retry had a higher p95. A mixed midpoint recovery
at 1,024 rose from 72.021 to 82.501 µs. With 512 decisions, eager
restore at 16 namespace bytes rose from 271.646 to 292.5 µs.
At 65 bytes it fell from 744.708 to 350.251 µs. A smaller image and
a cheaper individual lookup are separate outcomes.

Of 185 previously flagged comparisons, 93 did not increase and 92
increased. Seven exceeded the screen of six higher pairs, at least
0.5 µs more time, and over 10% median or 20% p95 growth. They include
the append boundary, sparse PUT, mixed decode and PUT, mixed midpoint
recovery, mixed reconciliation with no removals and both timings
for a five-removal overlap. The evidence includes every increase,
including those below that screen.

In that earlier study the historical comparison met all 49 targets.
Its evaluator still flagged 161 increases, 143 in receipt workloads,
11 in removal workloads, four in contexts, two in recovery and one
in appends. Its older baseline differs from the working baseline in the tables.

### Variation across paired runs

Eleven series were repeated with the same sources and eight fresh
sequential pairs per series. Each cell shows the medians, percentage
change and number of pairs in which the candidate took longer.
Both runs are shown because the timing spread can be substantial.
Across the wider comparison, 25 median and 12 p95 cases crossed the
adverse thresholds in both runs. Seven decode medians lost all 16
pairs. Of 113 initial median flags, 71 fell outside the selected repeat.

| Case | Initial median µs | Repeat median µs |
| --- | ---: | ---: |
| Sparse appends, 2,048 | 389.062 → 647.938 (+66.5%, 5/8) | 392.209 → 430.729 (+9.8%, 5/8) |
| Two-write bursts, 2,048 | 406.729 → 438.500 (+7.8%, 6/8) | 397.792 → 620.020 (+55.9%, 6/8) |
| Partial siblings, 1,024 | 946.604 → 599.958 (-36.6%, 1/8) | 1,054.937 → 982.229 (-6.9%, 3/8) |
| Late root, 1,024 | 930.979 → 591.833 (-36.4%, 1/8) | 794.667 → 902.063 (+13.5%, 4/8) |
| Exact, 256 removals | 70.834 → 84.688 (+19.6%, 6/8) | 71.145 → 76.895 (+8.1%, 7/8) |
| Mixed, reverse, no removals | 116.375 → 152.750 (+31.3%, 7/8) | 114.938 → 152.605 (+32.8%, 6/8) |
| Mixed, reverse, 256 removals | 171.104 → 220.500 (+28.9%, 7/8) | 174.458 → 207.229 (+18.8%, 7/8) |
| Mixed alternating, 1,024 | 29.166 → 22.438 (-23.1%, 0/8) | 37.709 → 22.542 (-40.2%, 0/8) |
| v4 decode, 190 values | 354.000 → 353.771 (-0.1%, 5/8) | 341.562 → 365.312 (+7.0%, 6/8) |
| Exact cleared decode, 192 | 36.896 → 49.104 (+33.1%, 8/8) | 38.729 → 50.896 (+31.4%, 8/8) |
| Sparse merged decode, 192 | 109.104 → 111.396 (+2.1%, 4/8) | 113.374 → 129.062 (+13.8%, 6/8) |
| Point batch, 512 | 65.146 → 91.041 (+39.8%, 6/8) | 104.249 → 103.333 (-0.9%, 4/8) |
| Point decode, 512 | 413.166 → 915.917 (+121.7%, 8/8) | 333.833 → 805.438 (+141.3%, 8/8) |
| Root PUTs after rejoin, 256 | 3,788.729 → 86.188 (-97.7%, 0/8) | 5,952.042 → 67.959 (-98.9%, 0/8) |
| Density crossings, 256 | 101,609.270 → 2,319.416 (-97.7%, 0/8) | 107,705.417 → 2,854.229 (-97.3%, 0/8) |

## Verification and reproduction

From the Mix project root on the pinned toolchain, run the following.

```sh
mix deps.get --check-locked
mix format --check-formatted
mix compile --warnings-as-errors
MIX_ENV=test mix compile --warnings-as-errors
mix test --warnings-as-errors
mix test --include extended --warnings-as-errors --seed 0
DITC_SEED=17 DITC_STEPS=96 mix test test/differential_test.exs --only extended
just test-properties coverage
python3 -B -m unittest discover -s bench
python3 -B scripts/check_mutations.py
mix ci.check
mix precommit
just quality
```

For a matched comparison, prepare a separate source copy with the
locked dependencies. Run with a new output directory.

```sh
export ERL_FLAGS="+S 2:2"
python3 -B bench/paired.py /path/to/baseline /tmp/ditcs-pairs
python3 -B bench/paired.py --summarize /tmp/ditcs-pairs
mix run --no-start bench/history_cost.exs history 1
mix run --no-start bench/history_cost.exs cold 1
mix run --no-start bench/history_cost.exs space 1
mix run --no-start bench/history_cost.exs removals 1
```

The [performance guide](guides/performance.md) defines the workloads.
The integrated tests in `test/integrated_test.exs` exercise
contradictory images, measured growth, interrupted reads, copied
contexts, stale materializations, legal transfer and the next event.
For the integrated comparison, run `bash reproduce.sh quick` and
`bash reproduce.sh timing` in the separate evidence directory with
a fresh absolute `OUT` path for each. The measurement inputs and
case orders are included there.

For the 89-file comparison, start in its separate evidence directory.
Run each command separately. That comparison uses its own
frozen candidate and reference.

```sh
export ERL_FLAGS="+S 2:2"
out=$(mktemp -d)
python3 -B kit/run.py verify
for op in check trace pair memory focus historical regress replay
do
  python3 -B kit/run.py "$op" "$PWD/final" "$out/$op"
done
python3 -B kit/publication/refresh.py "$PWD/final" "$out/publication"
```

The separate batch and index comparison uses its own evidence
directory and scripts. In that directory `base` has 85 files and
`final` has 89. Its reproduction commands are below.

```sh
export ERL_FLAGS="+S 2:2"
out=$(mktemp -d)
kit=$PWD/kit
elixirc --warnings-as-errors -o "$out/before" base/lib
elixirc --warnings-as-errors -o "$out/after" final/lib
mkdir "$out/pairs"
(cd "$out/pairs" && python3 -B "$kit/timings/pairs.py" \
  "$out/before" "$out/after")
python3 -B companion/run.py base "$out/original" --extra
python3 -B companion/run.py final "$out/current" \
  --compare "$out/original" --extra
```

The independent probes, models, earlier sources and raw timing results
are separate from the library distribution.

The extended suite passed 216 tests and one property. The ordinary run
excluded three extended tests. The coverage run measured 94.23% of
executable lines. Coverage alone cannot establish an invariant.

The retained verification record includes 531,441 ordered state pairs,
16,777,216 ordered column unions, 8,192 deep unions and 960 block unions. The
column oracle computes whole-column bit sets and constructs the private
directory independently. Its old rank-map fixture is incompatible with
the new directory. The 476 stable structural output checks agreed.
Across 1,944 positive and modified packet cases both builds produced
identical bytes or rejection results and verifier behavior. Both
peer directions matched for the canonical packet fixtures.

The batch checks covered 1,296 register steps, 900 independent interval
pairs, 192 four-cell cases and 65,536 aligned merge and order cases.
Raw replay includes private indexes and spatial layouts. Against the
98-file input, the first batch difference is at observation 302.
A residual pair carries the bounds 1 and 12. Against the 89-file
input, a unary layer changes observation zero, the first depth-three
sparse PUT. Each pair of records encodes to identical bytes. Earlier
comparisons isolated mixed positions at batch observation 290 and the
origin index at widths observation 99,655.

The replay observer checks stored bounds and live minima, recomputes
origin sums and position tries from bindings, expands spatial layers,
factors columns and materializes focused paths. It changes only the
observations. Subsequent calls use the actual implementation outputs.
The observer compares owners, records and decision outcomes. It omits
the private request ledger and cannot test external fencing or storage.
Both the 98-file and 89-file comparisons agree on 655,011 projected
observations across register, sibling, clock, replay, remote and copied-input probes.
These include the results of 39,600 seeded commands with retries.
Public restart outputs also agreed across eight 320-step traces.

The recovery trace checked 360 decisions, 3,240 replays, 3,240 staged
retries, 3,240 protected retries and 531 missing-parent combinations.
A separate older private image contained 360 mixed PUTs and 361
ownership decisions. Both restore modes reproduced the saved PUT
packet bytes and original successor revisions.

The decision matrix also ran 1,408 commands in three state variants,
with 4,224 checks each for direct retry, detached decision, recovery,
conflicting input and wrong caller. The range oracle checked 963,072
single-grid inserts, 43,037 two-cell inserts and 4,587,520 ordered
singleton unions. Isolated builds detected 55 targeted faults at the
intended assertions, including the original 30. Eight separate controls
exercise the structural changes. A rolling-read perturbation can leave
the warm result unchanged. Removing the optional lineage index exposes
the incorrect supplier during independent recovery. The focused cases in
`structural_test.exs` cover private layout invariants, competing
histories, transitions and damaged evidence.

The three bounded TLA+ models visited 1,294, 24,034 and 158 distinct
states. All 14 negative configurations gave expected violations,
including two deliberate reachability witnesses.
Both SMT inputs gave all 12 expected answers. The
independent Python checks include replay, faults, all five-write
histories and 128 seeds of 120 actions on 16 cells. These checks
cover finite models. They do not establish adapter durability.

An additional migration check covered 1,068 receipts at 12 namespace
widths in each restore mode. It compared public bytes, original
revisions, retry, detached image recovery and staged decisions for
prefixes, mixed histories, clear, fork, transfer, join and void.

The local runtime checks used Elixir 1.17.3 on OTP 27.3.4.9 and
Elixir 1.20.4 and 1.20.5 each on OTP 29.0.5, 29.1.3 and 29.2.
They included the extended tests and a clean consumer. The other CI
versions were unavailable locally, including Elixir 1.18.6 and 1.19.7
and OTP 25.3.2.21, 26.2.5.21, 27.3.4.21 and 28.5.0.10.

The pinned build also passed formatting, strict compilation, Credo,
Dialyzer, dependency checks, documentation, Markdown, local links,
workflow checks, the package build and the packaged consumer.
These results describe the tested versions and data. They do not
guarantee the same performance for other workloads or machines.
