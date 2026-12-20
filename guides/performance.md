# Measuring record and history costs

Run `just bench` for the short comparison. Setup, correctness checks and
packet sizing happen outside the timer. Each result comes from 25 warm-ups
and 201 observations. The script checks expected live bindings, record
and token membership, delayed writes and actual future witnesses. The
depth-96 point has 96 significant ones. The 65,536-height jump takes place
on the right half after the left writer advances. Timing excludes that
advance.

## Reproduce a comparison

Keep a separate source copy of the baseline, including local changes,
Mix files and fetched dependencies. Use the same pinned toolchain for
both builds. Run from the candidate checkout with an unused output path.

```sh
python3 bench/paired.py /path/to/baseline /tmp/ditc-results
python3 bench/paired.py --summarize /tmp/ditc-results
```

The first command builds both projects, runs the candidate's scripts
against each build in eight fresh sequential VMs per series and writes
raw output, source hashes and CSV summaries. The second regenerates the
summaries. Empty, duplicate or inconsistent case sets fail the comparison.
Run with the default dev build paths. Close competing builds.
Build order alternates. The case order codes are 1, 4, 2, 3, 4, 1, 3, 2.
Every code runs once with each build first. Use distinct switch bits
for two independent reversals. Rotating a pair and reversing it with
the same bit would cancel the change. The median and p95 columns give
the medians of the eight run medians and eight run p95s. Changes are
relative to the baseline. A negative number means the metric decreased.
Read submicrosecond measurements cautiously.

Run an individual series with a round number to select order.

```sh
mix run --no-start bench/compare.exs 1
mix run --no-start bench/sync.exs 1
mix run --no-start bench/boundary.exs 1
mix run --no-start bench/cost.exs 1
```

- `sync` splits blind root writes evenly into two consecutive blocks or
  odd and even deliveries. Mixed uses an explicit left side and sparse
  right side. Each case warms up 25 times and samples 101 calls. Before
  timing, it checks every issued binding against both inputs and the
  result, including exclusion of the next issued write.
- `boundary` varies 30 through 35 bindings per side, holding one side
  or the total fixed, swapping arguments and including singleton inputs.
  It separates disjoint, common, cleared, mostly removed and mixed states
  from map operations with the same keys. It reports 101 individual calls,
  separate reduction counts and the median of seven batches of 51 calls.
  A second batch series uses a fresh process with a large initial heap.
  The probe fails on a garbage collection trace during that control.
- `cost` times exchange, ingestion, membership, history union, encoding,
  decoding, proposal, full decision and replay. The sequential workload
  replaces one value through 2,048 PUTs. Each checkpoint measures one
  decode of a locally generated full state in Erlang external term format
  (ETF), checks equality and separately measures recovery of the last
  and halfway requests. The fine v2 decoder and the 256-request sparse
  ETF decode also run in fresh processes for 201 samples, once with the
  normal heap and once with a large initial heap. A collection invalidates
  the latter control. The rows named `restore`, `restore_fresh` and
  `restore_no_gc` time only `:erlang.binary_to_term/2` on prebuilt bytes.
  They exclude `Commit.restore/2`, authority checks, storage and replay.
  Never deserialize remote terms as an authority snapshot.

Allocation figures use one separate call under OTP call-memory tracing.
Shared and flat word counts use the VM diagnostics
`:erts_debug.size(term)` and `:erts_debug.flat_size(term)`.
The results exclude some off-heap storage and do not measure resident
memory. The boundary and allocation probes target the pinned runtime.
Timings omit network traffic, envelope authentication and durable I/O.

## Interpreting the workloads

With no gaps a prefix can cover many writes. With 128 consecutive writes
the cleared sparse record takes 20 bytes in the short comparison, versus
274 explicit. With 64 alternating writes the counts are 149 and 145.
An isolated depth-96 write takes 419 sparse bytes and 46 explicit.
Choose based on delivery patterns. Explicit is the default.

A cell stores a prefix and disjoint intervals. Up to 128 residual
runs fit in a tuple. Larger labels split by the highest differing bit of
the lower endpoints. The directory skips identical leading bits. For B
runs per block, directory depth D and W significant height bits, a point
probe takes O(D + log B), with D at most W. This is logarithmic for
regularly spaced endpoints. Powers of two can make D linear in the
number of chunks. Charge integer arithmetic separately by limb count.

A single run edit copies a bounded tuple and the affected directory
path. A bridge can consume many runs. On unequal directories a small
side can update the larger directly. Price the paths to the affected
runs and their neighbors in the current directory. The initial budget
is the larger run count. A word-sized singleton spends eight units
when the previous last endpoint fits in 64 bits. Its path is bounded
and it can touch at most two neighbors. Exhausting the budget restarts
the bulk operation on the untouched inputs. Pricing chooses a strategy
and never truncates the result.

When both child covers have directories, a small input can restrict the
search for shared heights. Each normalized input already lifted every
height that covered both children. A newly shared height therefore
occurs in both inputs. Collecting all heights from either one as runs
gives a superset of the possible lifts. Intersect it with **both**
complete child covers before lifting. If neither input fits the search
budget, intersect the child covers directly. Sorting k collected ranges
costs O(k log k) comparisons. Clipping a wide mask may still visit every
run it intersects. The representation depends only on normalized
intervals, so interior edits and bulk construction agree on canonical
output. A detached comparison can read the entire term.
A read with equal history lets PUT return its delta directly. For a
stale read, apply only authorized removals and the fresh write to the
current record. The client delta contains its read and the addition.

For batches on deeper trees, reuse the interval index where point paths
share a prefix. Keep the widest local label directly searchable. A
shallow tree can use its existing labels directly. A point index
groups nonzero coordinates by height and binary path,
including implicit trailing zeros. The origin is probed directly.
A narrow removal checks actual candidates against the opposite history.
For multiple heights, first sum the inclusive width of each interval
times one plus its cell depth. For bindings, budget one probe unit per
four opposing live entries. For pruning, use one unit per four opposing
cloud entries. If the plan exceeds the budget, filter actual entries
without enumerating the heights.
Otherwise probe by height and path, including the implicit origin.
Single points stored inline may be outside the cell. Confirm every hit
in the primary set and the original region. Charge separately for planning,
visited index nodes, candidate checks and updates. A single height may
match many bindings.

The index adds work on insert, delete and decode. It cannot supply a
binding, a footprint or proof of freshness.

For explicit records, direct deletion uses at most three fifths of the
live count or one dot, whichever is larger. Up to 32 eligible entries
use a sorted list. When both the difference and live map exceed 32,
a persistent set survives changes in density. Narrow edits can propagate
a hint without consulting it for survivor decisions. For two explicit
histories, a small packet can have too many removals for direct selection.
Compute its missing difference on that side after deciding survivors.
When the packet has no live entries, every dot in its complete explicit
cloud was removed. Reuse those dots, sorting only the small lists.
A sparse result has no difference index. Before using an explicit
removal index for deletion, verify distinctness, cardinality, presence
in the history and absence from the live map. Recompute on failure.
The first construction of the set and a general reconciliation can
require a scan. These indexes have no wire representation.

Sync tests survivors against the original opposite state. Equal
histories leave only common live keys, whose values must agree.
Otherwise a verified removal index permits direct deletion. The general
filter partitions live keys once. It reuses the map if nothing was
lost, deletes a minority or selects the survivors when at least half
were lost. Temporary lists cost linear space even on a miss. Repeated
deletions can copy many map paths. Density affects how much to copy,
never which bindings survive.

When two single-cell histories mix explicit dots and indexed runs,
one region can extend the other. The short path requires equal bases
and proof that both cover the same heights through the shorter
region's final endpoint, including all gaps. A matching subtree or
an exact run comparison supplies that proof. Counts alone cannot.

In that case, intersect the live maps and check every common payload.
For the shorter input, test its extra explicit dots against the longer
region. For the longer input, check the shorter cloud whenever a live
dot could fall outside the shorter region. The shortcut handles at most
32 extra runs and 32 explicit dots unique to the shorter input. Other
cases use the general filter. Cloud differences and live-map selection
can still take linear work.

For a fresh single-height, non-root allocation, insertion follows the
issued path. Only the new height can move to a parent. Check each
opposite local cover, removing that height when the entire sibling
is covered. Empty siblings need no intersection. At an indexed leaf
above its final height, the freshness check can return immediately.
Older candidates still require membership testing. Receiving a single
cell requires proof of complete coverage to skip it. Partial coverage
still needs residual masking. General merges index opposite ancestors
and share that index between both children. When owners rejoin, a
fresh write at the root can update its local cover even if the record
still has fragmented descendants. Replay uses the ordinary union.

A partial spatial layer records one height and its occupied cells.
An incoming root interval either covers that height everywhere or
leaves the layer intact. For a group with mixed heights, the receiver
can also keep the minimum and maximum over both residual children.
These bounds come from actual local coverage. A disjoint root edit
leaves the children intact. Any possible intersection, including a
hole inside the bounds, uses exact reconciliation. No sender hint or
previous delivery is required. For f alternating cells and n adjacent
disjoint root clears with bounded runs, construction and independent
receipt cost O(f + n) structural work. Missing bounds or repeated hits
can still cost O(fn), plus interval operations and output.

Above 32 live bindings a cloud-free prefix at the root or down a
single spatial path can carry the minimum live height. If a read
is on the same path, its prefix is contained in the record and it
ends strictly below that minimum, discard changes nothing. Holes
in the surviving heights are harmless. A survivor at the boundary
defeats the proof. The check takes the path length plus height
comparisons. Appending a dot to an indexed record takes one height
comparison to update the minimum. After filtering, the old minimum
is a lower bound. When a merge first forms a prefix, use one as
the lower bound for any large fragment that lacks a minimum.
For a batch that drops k bindings, probe up to max(32, k + 1)
heights, capped by the number of survivors. Check both the origin
keys and the non-origin index. With consecutive live heights and
an exact starting minimum, k removals can advance the minimum by
at most k. If the cap ends the search sooner, scanning the survivors
costs at most k visits. Bottom batches of fixed width therefore take
linear total work to maintain the minimum. Pre-existing gaps can
still force a scan per removal. Restoration recomputes the minimum
from primary bindings.

For a purely explicit read against a wide live map, another proof
checks each supplied key against the accounted cloud and the live
bindings. A miss in the cloud or a hit in the bindings requires the
usual clear. This can save a traversal of unrelated siblings. It
costs O(q) key probes and temporary entries for q supplied keys,
plus hashing, equality and persistent map work. Repeating q-key
detached reads q times can still take quadratic work.

The live index also tracks the sum of heights at the origin. Two
origin-only inputs need no spatial trie. For cloud-free leaves with
disjoint survivors, subtract the heights actually removed on each side
from the two sums. A shared live dot must count once, so overlapping
survivors require the sum of the merged keys. A missing sum also uses
the merged bindings.

Equal coverage lets a merge skip cross-pruning. A one-sided live key
then survives only in its own cloud and outside the opposite cloud.
With unequal coverage, common cloud dots are disjoint from both regions.

For two cloud-free leaves, a scan finds the first shared height beyond
the common prefix. A live dot already belongs to its own history.
Through the prefix, check whether the other side still has it live.
In the gap before that next overlap, keep it. From the overlap onward,
test the original opposite history. If no overlap follows the prefix,
the gap extends to the end. The scan runs only when the two leaves
have at most twice as many residual runs as total live entries.

For a purely explicit history opposite a cloud-free region, a scan
can establish that all explicit dots lie outside the region. Then the
histories are disjoint and both live maps survive in full. A hit sends
both records through ordinary filtering, including conflict checks.

For a tree, each lookup follows one path and tests each local cover.
Union additionally visits aligned nodes and subtracts inherited intervals,
which can split a residual. Charge for the actual intersections, residuals
and path lengths. The one-cell bound does not cover arbitrary deep trees.
A v2 packet can repeat shared coverage across leaves up to the entry cap.
V3 avoids an over-budget product. V4 addresses byte overflow. Limits can
prevent exchange. See [wire formats](wire_formats.md) and the
[measurement report](../CONFORMANCE.md).

### Expanded prefixes and residual runs

A spine with d prefix siblings and k separated tip heights can have
Θ(dk) gaps in a fully factored layout. The compact layout keeps the
effective children relative to the same outside cover. It can store
a split sibling too. A fragmented tip with two residual leaves
whose prefixes are zero can share a common cover once. As successive
heights lift into a fourth shared run, the same layout can form
incrementally along a spine of complete prefix siblings. This
conversion checks each affected label. A failed check leaves the
factored form available. The qualifying spine takes O(d + k + e)
entries for e residual edits. A point query selects one path.
Count comparison and arithmetic at the actual widths, along with
the entries emitted on exchange. Explicit factoring can still
expand the gaps when constructing a different profile or lifting
into an unrelated surrounding tree.

A broad interval scan streams ordered blocks. Each step consumes a
run, advances a block or emits part of the result. Before a small edit,
the directory estimates the cost of touching the relevant paths. If
the estimate exhausts the budget, recompute from the original inputs
with a bulk merge. Include this preliminary work. Directory creation
searches from both ends, then bisects the bracket. A split with a
smaller side of size s takes O(1 + log s) probes. The sum over splits
is linear in the input run count by charging the smaller side. Each
charged entry sees a side at least twice as large on its next charge
towards the root. Geometric endpoints still have quadratic total bit
width. A single lookup can visit every directory level.

## Fragmentation, retry and restore diagnostics

Run the following in separate VMs on the pinned development runtime.

```sh
mix run --no-start bench/history_cost.exs space
mix run --no-start bench/history_cost.exs cold
mix run --no-start bench/history_cost.exs history
mix run --no-start bench/history_cost.exs removals
```

The space diagnostic includes every retained entry and index in the
uncompressed ETF copy of the running authority. It checks the decoded
state and a halfway receipt for seven patterns through 2,048 requests.
This is separate from the compact `Commit.snapshot/1` image.
For these large terms
it uses `:erts_debug.size_shared(term)`, the VM's sharing-aware copy size.
Compare it only with the same diagnostic on the other build. The
separate flat count and external bytes include repeated references.
The 21-sample `restore` row times ETF decoding of a full state.
Historical replay uses 101 samples.
The cold diagnostic separates original state, an independent local ETF
round trip and a copy with the disposable index removed.
Client token conversion is outside
the timer. The history diagnostic checks both alternating phases, sparse
appends and encoding. The removal control varies overlap and density.
The position column identifies the request, append height in writes,
or removal count per input. Use a second argument from 1 to 4 for
case order. Each issuance sequence stays chronological. Whole sequences
use 21 samples. A p95 from 21 calls is the second slowest observation.

See the [measurement report](../CONFORMANCE.md) for costs and limits.
Measure staged and protected work separately. Projecting a private
snapshot, serializing it, restoring it and obtaining the first historical
receipt are four different operations. Include the anticipated number
of reads when comparing lazy and eager restoration.

## One-sided cells and the latest exact receipt

A single residual height may occur down a long path with an empty
sibling at every step. The spatial mask starts with two such edges and
extends by one bit pair per level. A single edge stays inline. Given
the mask, a new root run tests its height once. A narrow cell lookup
still follows the actual path. Opening one level for an edit preserves
the remaining mask. Two records with no bindings need only their
complete history union and the normal result indexes.

On a verified chain of resolving exact writes, the input of the last
decision is its effect history minus its own distinct addition. Removing
that dot recovers the input without replaying a span of additions.
The result is still checked against the caller's complete command.
The optimization requires the same immutable ledger and head. A raw
copy without shared evidence can still need all the supplier checks.
