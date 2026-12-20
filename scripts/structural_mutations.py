"""Source faults for compressed records, focused clocks and protected images."""


def check_structural(check):
    check("../ditc_set.ex", "p <= high and p < low",
          "p <= high or p < low",
          ["test a low survivor defeats", "refute Map.has_key?(result.live"], "structural")
    check("image.ex", "Map.put(acc, key, DITCSet.record(rec.scope, rec.history, live))",
          "Map.put(acc, key, rec)",
          ["test a stale read cannot delete", "assert {:ok, ^r} = Commit.read"], "structural")
    check("region.ex", "member?(delta, level), do: root", "member?(delta, level + 1), do: root",
          ["test a remote root run", "assert sync(copy(z), record(leaf))"], "structural")
    check("region.ex", "expanded_branch(union(l, leaf), union(r, leaf))", "expanded_branch(union(l, leaf), r)",
          ["test an ancestor edit", "assert DITCSet.contains?(s"], "structural")
    check("tree.ex", "replace(base, path, h)", "replace(base, path, h + 1)",
          ["test receiving a higher sibling", "assert dot =="], "structural")
    check("inputs.ex", "if size != MapSet.size(input.cloud) + 1", "if size < MapSet.size(input.cloud) + 1",
          ["test missing, cyclic and cross-scope", "assert {:error, :indeterminate}"], "structural")
    check("lineage.ex", "requests: r, lineage: {r, paths}", "requests: _r, lineage: {_, paths}",
          ["test losing the first supplier", "assert {:error, :indeterminate}"], "structural", also=[("true <- shared?(s),", "_ <- shared?(s),")])
    # Substitute one replayed field before either snapshot representation is checked.
    owner = "Map.fetch!(s.owners, rev)"
    check("authority.ex", owner, f"put_elem({owner}, 0, who)",
          ["test a group cannot transfer", "assert {:error, :indeterminate}"], "structural")
    # Isolate the two expansion guards from the redundant active-cut replay.
    expansion_only = [("DITCSet.Authority.validate(loaded, groups)", "{:ok, loaded}")]
    check("ownership.ex", "true = g == prior + 1", "true = g >= prior",
          ["test a split must advance", "assert {:error, :indeterminate}"], "structural", also=expansion_only)
    check("dependencies.ex", "checked = dependencies(Map.get(rows, key), rows, scope, Map.put(seen, key, :checking))",
          "checked = dependencies(Map.get(rows, key), rows, scope, Map.put(seen, key, scope))",
          ["test a cyclic supplier", "assert {:error, :indeterminate}"], "structural")
    check("commit.ex", "Region.equivalent?(a.region, b.region)", "Region.equivalent?(a.region, a.region)",
          ["test a restored historical read", "assert {:error, :request_conflict}"], "structural")
    check("ownership.ex", "true = path?(d, x)\n    add", "_ = path?(d, x)\n    add",
          ["test a split path cannot", "assert {:error, :indeterminate}"], "structural", also=expansion_only)
    check("../ditc_set.ex", "sum - origin_sum(left, 0) - origin_sum(right, 0)",
          "sum - origin_sum(left, 0) + origin_sum(right, 0)",
          ["test opposing removals at the origin", "assert r.positions =="], "structural")
    check("region.ex", "{h, bits} when side == 0 -> {:layer, h, bits, 0}",
          "{h, bits} when side == 0 -> {:layer, h, 0, bits}",
          ["test one-sided residuals", "assert DITCSet.contains?(z, dot)"], "structural")
    check("lineage.ex", "History.drop_dot(last.history, dot)", "History.add_dot(last.history, dot)",
          ["test the verified latest receipt", "assert {:error, :request_conflict}"], "structural")

    check("authority.ex", owner, f"put_elem({owner}, 1, w)",
          ["test an ungrouped live stamp", "assert {:error, :indeterminate}"], "integrated")
    check("authority.ex", "map_size(steps) == g", "map_size(steps) <= g",
          ["test an ungrouped live stamp", "assert {:error, :indeterminate}"], "integrated")
    check("ownership.ex", "before.tree === after_stamp.tree", "kind != :receive and before.tree === after_stamp.tree",
          ["test unchanged receipts", "assert map_size(s.shares) == 2"], "integrated")
    check("ownership.ex", "when d >= 56", "when d < 0",
          ["test deep transfers", "assert :erlang.external_size(image) <"], "integrated")
    check("region.ex", "if overlaps?(delta, lo, hi),", "if overlaps?(delta, lo, hi) or lo <= hi,",
          ["test independent root deliveries", "assert b - a <"], "integrated")
    check("region.ex", "{0, _}, {0, _}} = tree, {_, []} = sibling, side),",
          "{0, _}, {0, _}} = tree, {_, []} = sibling, side) when side < 0,",
          ["test editing either half", "assert :erts_debug.flat_size(changed) <"], "integrated")
    check("inputs.ex", "_ when size > 0 and h.region", "_ when size < 0 and h.region",
          ["test rolling reads restart", "assert :erlang.external_size(image) <"], "integrated")
    check("lineage.ex", "if absorbs and Map.get(s.records, scope) === last,",
          "if absorbs or Map.get(s.records, scope) === last,",
          ["test a stale materialization still needs", "assert Map.has_key?"], "integrated")
    check("region.ex", "when tuple_size(runs) == @column_runs - 1",
          "when tuple_size(runs) == @column_runs + 1",
          ["test successive local clears", "assert :erts_debug.flat_size(final) <"], "integrated")
    check("../ditc_set.ex", "next_live(live, index, elem(a.scope, 0), low, budget)",
          "next_live(live, index, elem(a.scope, 0), low, min(0, budget))",
          ["test deleting successive minima", "assert after_calls - before <"], "integrated")
