# Transferring writers and recovering a decision

Establish one seed per namespace. A revision identifies an active writer.
Keep a consistent authority registry for each namespace. A holder is an
authenticated principal authorized to consume that revision. Keep proposals,
stamps and provisional outcomes inside the application's trust boundary.

## Commands

Pass a command to `DITCSet.Commit.propose/4`. The caller and request ID
are binaries. The adapter serializes `DITCSet.Commit.decide/2` against the
latest state and persists the resulting state before returning the outcome.

| Command | Revisions consumed | Successors |
| --- | --- | --- |
| `{:put, rev, token, value, mode}` | One | Updated writer and recoverable delta |
| `{:clear, token}` | None | Recoverable clear delta |
| `{:receive, rev, snapshot}` | One | Same rights with merged history |
| `{:fork, rev, other}` | Parent | Left for caller, right for other |
| `{:transfer, rev, other}` | One | Complete stamp for other |
| `{:join, left, right}` | Both | One combined writer for caller |
| `{:void, rev}` | One | Advanced writer and irrevocable non-write |

For a join, both revisions must belong to the caller. Transfer first when
the holders differ. A duplicate transfer request can return the original
receipt, even if a later transaction consumed the new revision. Only a
successful conditional decision can exercise rights.

## Keep recovery evidence

Persist the record update, full successor stamps, active holders, lineage
generation, request fingerprint and recoverable effect in one decision. A
checksum alone cannot recover a payload. Serialize incoming record syncs
with that decision to avoid overwriting a concurrent merge.

Use `DITCSet.Commit.recover/4` with the scope tuple for writes and clears,
or `:ownership` for lifecycle commands and voids. A recognized request
replays the original effect. The example model has no expiry policy.
Separate request tables can each accept the same client request.

If a crash leaves an uncertain result, block the affected authority. Only
a provably private attempt can be discarded. Check snapshots against
independent surviving evidence, including clears. Losing every copy of a
decision and its fence defeats rollback detection.

The test adapter exercises deterministic crash points in memory. Building
a durable adapter requires specifying which failures its storage survives.

## How long does a decision matter?

Replaying a complete delta performs a join. Retrying a request can
instead allocate a new dot unless the service recognizes the caller,
scope and ID. Two records containing 24 can be identical even if the
earlier request wrote 16 in one execution and 20 in the other. A retry
of 16 must return the first receipt in one and conflict in the other.

The register must preserve evidence for any delta still allowed to
arrive. The allocator must prevent reuse of a spent revision. A service
offering retry recognition must separately define its routing domain,
recognition window and recovery guarantees. This implementation keeps
every decision. Both restore modes preserve the same receipts.

A service could store immutable decisions transactionally and cache
recent results. It would still need to protect suppliers and revision
evidence and consult the authoritative decision on a cache miss. A
missing cache entry cannot establish that a request is new. The
library provides no persistent store or expiration protocol.

## Independent writers

A revision still has the form `{namespace, nonnegative_integer}`. The root
starts at zero. Each successor takes one plus the maximum generation of
its consumed owners. Number the first fully owned cell in binary heap order
with the root at one. Pair its index minus one with the generation using
Cantor pairing. Two disjoint owners cannot have the same first cell. Any
later owner of that same cell descends from its previous authority, so its
generation strictly increases. Join takes both generations into account.

Inside a namespace transaction, `DITCSet.Adapter.conflict_keys/1` identifies
the consumed revisions, request key and affected record, if any. Check
each consumed owner and insert the new revisions atomically with the
request, record and request index update. Serialize shared keys, including
those accessed by sync or recovery. Protect linked immutable requests
against deletion or replacement. A retry reads the original decision
without consuming another owner. An adapter may transact on disjoint
subsets independently. Never replace all of storage with a stale snapshot
of the namespace. The test adapter remains serial.

Two proposals against the same predecessor can compute the same number.
Only an authoritative decision may issue it. Never stage more work from
an uncommitted successor. The reference state is opaque. Its private term
layout is neither a persistence format nor an upgrade protocol.

## Retaining and replaying requests

A PUT fingerprint binds the read token, payload and representation. Its
key binds the domain, authenticated caller and request ID. Revision
references in the outcome always belong to the original decision. Reuse
of the ID with a different fingerprint is a conflict, even for two
contexts containing the same number of writes.

The reference log retains one immutable entry per decision. For a
matching history in the same scope, a link identifies the prior evidence.
An exact PUT adds the issued dot. A sparse PUT retains the actual new
region as well as the dot. A clear retains its context and issues no
revision. Lifecycle commands and prefix histories can keep direct
receipts. A direct prefix receipt stores the original and resulting
prefix heights, the actual dot, payload and successor revision. A
stale or remote context can require a full base. No request expires.

A blind PUT has an empty client context. For repeated reads, the log
can refer separately to the original input and the supplier of the
joined record history. Each receipt still replays the exact command
effect. In particular, a blind PUT alone cannot remove the earlier
siblings. A later resolution can use the joined evidence only on a full
history match. Independent inputs may still require full bases. An empty
clear needs no parent. A repeated receive may refer to an earlier
identical anonymous snapshot from the same caller. Keep that receipt
and its dependents together.

A per-scope index keeps the latest linked receipt. When that head
changes, it can also keep the departing command's input history under
the exact key of the decision that supplied it. This happens at powers
of two and their midpoints starting at 32 linked commands. Independent
bases and blind inputs supply no such checkpoint. Short request keys
use a length-delimited binary internally. Long keys and ownership keys
remain tuples. Scope, caller and every byte of the ID still count.

For a recent exact addition, lookup can walk back up to 16 links from
the head, removing the actual later exact dots and the target dot from
the cloud to recover the target's input. A blind step uses its joined
history for this purpose. A clear adds no dot. A sparse step or broken
chain ends this shortcut. A checkpoint can supply the input directly
or the result to undo. A historical shortcut still checks the required
parent links. Missing evidence makes reconstruction indeterminate.
The current head has its own full receipt. Removing the optional index
leaves every outcome recoverable from the complete immutable log.

A resolving read takes the preceding effect as its input. A blind
write takes an empty input but can supply its joined history to a
later read. A clear issues no dot. Verified links between these
decisions form paths in the immutable request map. Each path starts
from the actual client history, which may be nonempty. A direct
input needs no index until another request depends on it.

Input roots at triangular depths bound reconstruction on a length n
path to O(√n) additions. The original command and its own effect
remain distinct from the joined supplier. A change of head need
not invalidate earlier verified paths. A resolving PUT or clear
that covers the entire verified path absorbs its earlier effects.
Replay skips sync only for that path and an exact match to its last
effect. A branch, a blind head or a changed record uses ordinary sync.
A staged proposal never supplies missing evidence.

A raw copy can lose sharing. When available, the VM's identity probe
lets a detached ledger take the ordinary supplier walk instead of
comparing two full maps. Identity never authorizes a result. Reusing
the proof always requires exact ledger equality. The ordinary route
can still visit every required dependency. A missing supplier makes
the result indeterminate, including after a staged retry.

In a one-behind sequence the input at i omits write i − 1. A separate
table stores an input as an earlier immutable input plus a genuine dot
only after comparing the complete resulting history with the supplied
read. It does not depend on retaining an unrelated receipt as its
supplier. When the relation breaks, a nonempty exact input can
start a fresh segment. A later link must match that input plus
the actual intervening addition. Its scope, cardinality and every
member matter. The image stores each independent base in full.
Periodic anchors bound reconstruction on a one-behind path.
Their spacing grows with the square root of the number of dots.
A copied client context still costs its actual size to compare.

Checking the head or counting requests cannot validate an older
chain. Even after warming, removing a required parent and inserting
an unrelated request of the same size makes that recovery indeterminate.
A staged retry must make this check again inside the protected decision.
Recovering each of n explicit histories can also involve Θ(n²) total
dot occurrences. Account separately for link checks, building the
requested context and joining the effect into the current record.

A private retry keeps the scoped request key and full command fingerprint.
It retains no request map or staged outcome. Decision looks up the current
protected evidence again and compares the full fingerprint. A different
command conflicts. A missing selection is indeterminate. The same command
in a different execution supplies that execution's original revisions and
effect, even if the staged revision numbers happen to match. Keep the
proposal local to the trusted boundary. Its own client context can be
large. A retry still serializes with its request and affected record.

Persist the immutable evidence and independent freshness fence. There
is no general cross-build ETF persistence contract. A real adapter owns
schema migration, complete redo, access control, publication ordering
and rollback detection.

## Retrying inside one transaction

Use `DITCSet.Commit.retry/4` when the authenticated caller repeats a
command and the adapter can protect the entire lookup and replay in one
transaction. Lock or condition on the scoped request, its immutable
evidence and the affected record. For ownership commands the domain is
`:ownership`. The adapter must check authority freshness independently.
The retry checks the same fingerprint as a staged decision, obtains the
winner from the protected state and reconciles its effect. It issues
nothing. Persist any repaired materialization before replying.

A missing selection returns `{:error, :indeterminate}`. A different
command under the same key returns `{:error, :request_conflict}`.
Never convert uncertainty into a new write. For new commands or work
that must be staged outside the transaction, keep using
`DITCSet.Commit.propose/4` and `DITCSet.Commit.decide/2`. A staged retry
still needs both lookups because the authoritative state can change.

## Projecting local snapshots

`DITCSet.Commit.snapshot/1` returns an opaque private term. It
retains all owners and stamps, records, every request, linked heads,
joined blind histories, counts, input values and checkpoint supplier
keys. It omits derived acceleration structures. The private v2 image
groups owners descended from the same fork when their exact event
trees agree. Each right retains its own holder, generation and identity.
A transfer preserves the event history. A receive keeps the group
only when merging the actual snapshot leaves the complete event
tree unchanged. The old revision is spent in either case. Events,
divergent receives and joins leave their groups. Deep splits use
the parent and a branch bit or an explicit starting path. A wide
transfer can reference its producer and retain the selected branch.

Restoration expands every owner and checks the whole active partition.
It follows consumption from the seed holder, checking the inputs,
holders, generations, complete identities and successor references.
A join waits for both of its actual parents. A PUT preserves the
identity, so its successor identifies the unique next generation.
The replay verifies the issued witness. For one unpartitioned root
with only exact or blind PUTs and clears, distinct heights covering
the full interval and matching revisions prove the same result.

Every terminal stamp must match one active entry, and every consumed
edge must be explained exactly once. Missing, duplicated or stale
rights make the image indeterminate. A legacy image without a separate
seed holder uses the first consumption or the still active seed.
An imported record at revision zero supplies no allocation rights.
These checks establish consistency within the protected image.

Both restore modes reconstruct each retained head's client read from
the request log and check its scope, command fingerprint and outcome.
A blind write has an empty client read even when it supplies a joined
history to later reads. A mismatch returns `{:error, :indeterminate}`.
A stale record can still be repaired by replaying a verified effect.

Keep the entire projection under the same atomicity, integrity and
independent freshness guarantees as the full state. Fence writers
during restore. Counts and local checks cannot detect a forged image
or a complete rollback. Never load external terms into this interface.

Decoding an Erlang external term reconstructs a term in memory. Even
with the `:safe` option this does not establish authenticity, freshness
or permission to issue. Restoring the private image checks its directory
and evidence under the adapter's guarantees. A subsequent recovery
selects the authoritative receipt and reconciles the committed effect.
These are separate costs.

Both restore modes validate references, rebuild the live index where
needed, recover shared values and establish eligible resolving chains.
The default defers the separate joined checkpoints. A cold lookup
does not update those checkpoints. Use the result of
`DITCSet.Commit.warm/1` or pass `:eager` to `DITCSet.Commit.restore/2`
to materialize them. Neither operation allocates events or publishes
outcomes. Stop on missing evidence. The snapshot tag is private and
independent of the record and token wire versions.

The durable checkpoint directory contains supplier keys. The warm
histories live in a separate map. Projection omits that map without
walking the other scopes. In a namespace longer than 64 bytes the
private cloud, linked additions and request keys can use scope-relative
identifiers. Lookup checks the namespace before using a local key.
Live bindings, public receipts and wire packets retain their full scope.
Each caller can share multiple distinct immutable receive inputs.
A hash selects candidates. Exact equality decides reuse. Every
dependent decision retains its original supplier key, including
across migration. Remove no supplier on the basis of age.

Restoration also accepts an authenticated legacy cold v1 image with
rank-indexed blocks. It converts every stored run label and rebuilds
point indexes before replay. To migrate, fence issuance, verify the
source image and independent current revision, restore eagerly, compare
the records and receipts, and atomically persist a fresh projection
under that fence. Keep the old image until the replacement is verified.
Raw running structs and unauthenticated terms are outside this path.
