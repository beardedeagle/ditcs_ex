"""Additional assertion-specific controls for normalized clears, receipts and V2."""


def check_tuning(check):
    check("region.ex", ":partial -> merge(tree, delta, nil, nil)",
          ":partial -> add_fresh(tree, delta, h)",
          ["test one-sided additions", "assert merge(r, whole) == expected"], "independent")
    check("region.ex", "member?(cover(tree), h) ->", "member?(cover(tree), h) or tuple_size(tree) == 3 ->",
          ["test ascending and descending", "assert Region.member?(root, j)"], "independent",
          also=[("root = combine(cover(tree), delta)", "root = if tuple_size(tree)==3, do: cover(tree), else: combine(cover(tree), delta)")])
    check("region.ex", "p >= Blocks.high(runs)", "p + 1 >= Blocks.high(runs)",
          ["test both v2 orientations", "assert DITCSet.contains?(t,"], "independent",
          also=[("_ when is_integer(elem(p, 0)) -> member?(p, h)", "_ when is_integer(elem(p, 0)) -> member?(p, h + 1)")])
    check("region.ex", "{p, []}, &prefix_gaps/3", "{p - 1, []}, &prefix_gaps/3",
          ["test both v2 orientations", "assert {:ok, ^bytes} = Codec.encode(copy(t))"], "independent",
          also=[("do: {child, sibling}", "do: {child, put_elem(sibling, 0, max(elem(sibling,0)-1,0))}")])
    check("requests.ex", "with :ok <- linked(requests, parent), do: {:ok, h}", "{:ok, h}",
          ["test missing transitive evidence", "Commit.recover(bad, @scope"], "independent")
    check("requests.ex", "prior === h ->", "prior === h or MapSet.size(prior.cloud) == MapSet.size(h.cloud) + 1 ->",
          ["test same-size read of the opposite sibling", "Commit.retry(cold,"], "lagged_read")
