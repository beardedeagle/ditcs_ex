# How a clock event becomes a record version

A writer owns intervals on a number line. Its clock records absolute heights
over those intervals and whatever it has learned about the rest of the
line. The point at zero is `<<>>`. The right half starts at `<<1::1>>`.

## Follow one write

Split a fresh writer. The left writer takes two steps while the right writer
is idle. The right writer receives the left snapshot, then writes. The
heights change as follows.

| Step | Left | Right |
| --- | ---: | ---: |
| Right writer before receipt | 0 | 0 |
| After receipt | 2 | 0 |
| After the local event | 2 | 2 |

The fill adds heights 1 and 2 across the right half in one event. Its
witness is `{namespace, <<1::1>>, 2}`. Comparing against the first row
would incorrectly select the sender's point. The second row is the only
valid starting point for the local change.

Fill can also raise several disconnected cells. The first changed point
and its new absolute height name the event. Its footprint contains every
added range. When fill does nothing, grow selects the branch requiring
the fewest expansions, then the fewest descents, then the right branch.

## Account for partial delivery

Suppose one root issues two blind writes. Deliver the second delta alone.
At zero, a threshold of two would also include the first write. A replica
with that threshold and no binding for the first write would discard it
on arrival. Store the second dot explicitly, or store its verified run
from two through two. Both leave the first write unknown.

When a record arrives, compare each live binding to the other record's
original history. A common binding must agree on its payload. A one-sided
binding survives when the other side has never accounted for it. Only then
union the histories. A cleared record and a live record can have identical
histories, so equality checks must also include live bindings and scope.

A token can authorize a replacement at a replica missing the old write.
Keep the supplied context in the delta so later delivery suppresses that
old write everywhere. Pass an empty token for a blind write.
