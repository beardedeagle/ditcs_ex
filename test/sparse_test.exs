defmodule SparseTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.{Clock, History}

  defp issue(keys, mode) do
    {:ok, w} = Clock.seed("n")

    Enum.map_reduce(keys, w, fn k, w ->
      {:ok, s} = D.new("n", k, "i")
      {:ok, w, _, delta} = D.put(w, s, D.blind(s), "v", mode)
      {delta, w}
    end)
  end

  test "gaps survive late delivery, promotion and cloud pruning preserve live bindings" do
    {[a, b, c], _} = issue(~w(x x x), :sparse)
    {[_, b0, c0], _} = issue(~w(x x x), :exact)
    {:ok, partial} = D.sync(b, c)
    assert partial.history.region == {0, [{2, 3}]}
    refute D.contains?(partial, {"n", <<>>, 1})
    {:ok, mixed} = D.sync(b, c0)
    assert MapSet.size(mixed.history.cloud) == 1
    assert {:ok, ^partial} = D.sync(mixed, c)
    {:ok, all} = D.sync(partial, a)
    assert all.history.region == {3, []}
    assert MapSet.size(all.history.cloud) == 0
    assert {:ok, ^all} = D.sync(all, b0)
    assert map_size(elem(D.get(all), 0)) == 3
  end

  test "19 identical received dots cannot distinguish the scope assigned to height 2" do
    for key <- ~w(x y), mode <- [:sparse, :exact] do
      {[a, b, c], _} = issue(["x", key, "x"], mode)
      {:ok, s} = D.sync(a, c)
      refute D.contains?(s, {"n", <<>>, 2})

      if key == "x" do
        {:ok, all} = D.sync(s, b)
        assert map_size(elem(D.get(all), 0)) == 3
      else
        assert {:error, :scope} = D.sync(s, b)
      end
    end
  end

  test "a high bare dot stays bare even with the same final clock" do
    {[_, last], w} = issue(~w(x x), :exact)
    {:ok, s} = D.new("n", "x", "i")
    {:ok, root} = Clock.seed("n")
    {:ok, l, r} = Clock.fork(root)
    {:ok, r, _, _} = Clock.event(r)
    {:ok, r, _, _} = Clock.event(r)
    {:ok, joined} = Clock.join(l, r)
    {:ok, next, _, delta} = D.put(joined, s, D.blind(s), "v", :sparse)
    assert next == w
    assert elem(D.get(delta), 0) == elem(D.get(last), 0)
    refute D.contains?(last, {"n", <<>>, 1})
    assert delta.history.region == {{2, []}, {0, []}}
    refute D.contains?(delta, {"n", <<1::1>>, 2})
  end

  test "run union bridges holes, handles enormous ranges and collapses equal leaves" do
    huge = Integer.pow(2, 512)
    range = fn path, a, b -> History.singleton({"n", path, b}, [{path, a, b}], :sparse) end
    a = range.(<<>>, 1, 2)
    b = range.(<<>>, 5, huge)
    c = range.(<<0::1>>, 3, 4)
    d = range.(<<1::1>>, 2, 6)
    partial = History.union(a, b)
    assert partial.region == {2, [{5, huge}]}
    assert History.union(History.union(partial, c), d).region == {huge, []}
  end

  test "frozen contexts exclude new witnesses after subdivision and rejoin" do
    {[s], w} = issue(["x"], :sparse)
    old = D.context(s)

    {w, others} =
      Enum.reduce(1..70, {w, []}, fn _, {w, xs} ->
        {:ok, l, r} = Clock.fork(w)
        {r, [l | xs]}
      end)

    {:ok, w, future, delta} = D.put(w, s, D.blind(s), "next", :sparse)
    [dot] = Map.keys(elem(D.get(delta), 0))
    refute D.contains?(old, dot)
    assert Clock.height(w, elem(dot, 1)) == 2

    full =
      Enum.reduce(others, w, fn l, w ->
        {:ok, w} = Clock.join(l, w)
        w
      end)

    {:ok, _, s2, delta2} = D.put(full, future, old, "after", :sparse)
    [dot2] = Map.keys(elem(D.get(delta2), 0))
    refute D.contains?(s, dot2)
    assert Map.keys(elem(D.get(s2), 0)) |> MapSet.new() == MapSet.new([dot, dot2])
    # Raising the old threshold by one would already remove the next fresh write.
    assert elem(dot, 2) <= 2
  end
end
