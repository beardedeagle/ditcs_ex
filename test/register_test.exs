defmodule RegisterTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.Clock

  setup do
    {:ok, w} = Clock.seed("n")
    {:ok, s} = D.new("n", "workers", "1")
    %{w: w, s: s, blank: D.blind(s)}
  end

  defp values(s), do: s |> D.get() |> elem(0) |> Map.values() |> Enum.sort()

  test "29.1 worker count, stale read, resolution and replay", %{w: w, s: s, blank: blank} do
    {:ok, w, first, a} = D.put(w, s, blank, "8")
    {_, saved} = D.get(first)
    {:ok, w, both, b} = D.put(w, first, blank, "12")
    assert values(both) == ["12", "8"]
    assert {:ok, ^both} = D.sync(b, a)
    {:ok, w, pair, c} = D.put(w, both, saved, "16")
    assert values(pair) == ["12", "16"]
    assert D.contains?(c, {"n", <<>>, 1})
    refute D.contains?(c, {"n", <<>>, 2})
    {_, all} = D.get(pair)
    {:ok, _, final, d} = D.put(w, pair, all, "20")
    assert values(final) == ["20"]
    for delta <- [a, b, c, d, both, pair], do: assert({:ok, ^final} = D.sync(final, delta))
    assert {:ok, ^final} = D.sync(s, d)
    for h <- 1..4, do: assert(D.contains?(final, {"n", <<>>, h}))
  end

  test "29.2 partial delivery and an anonymous clock cannot remove workers", %{
    w: w,
    s: s,
    blank: blank
  } do
    {:ok, b, a} = Clock.fork(w)
    {:ok, b, _, late} = D.put(b, s, blank, "8")
    {:ok, log} = D.new("n", "log", "1")
    {:ok, b, _, packet} = D.put(b, log, D.blind(log), "debug")
    {:ok, _} = D.sync(log, packet)
    {:ok, a} = Clock.observe(a, Clock.peek(b))
    {:ok, _, local, _} = D.put(a, s, blank, "12")
    assert Clock.seen?(a, {"n", <<>>, 1})
    refute D.contains?(local, {"n", <<>>, 1})
    assert D.contains?(local, {"n", <<1::1>>, 2})
    {:ok, final} = D.sync(local, late)
    assert values(final) == ["12", "8"]
  end

  test "29.3 clear before delivery, equal histories, concurrent write", %{
    w: w,
    s: s,
    blank: blank
  } do
    {:ok, w, one, a} = D.put(w, s, blank, "8")
    {:ok, _, _, b} = D.put(w, one, blank, "8")
    {_, token} = D.get(one)
    {:ok, empty, clear} = D.clear(s, token)
    assert D.get(empty) == {%{}, token}
    assert {:ok, ^empty} = D.sync(clear, a)
    assert {:ok, ^empty} = D.sync(a, empty)
    assert {:ok, ^one, ^s} = D.clear(one, blank)
    {:ok, two} = D.sync(a, b)
    assert values(two) == ["8", "8"]
    {:ok, survivor} = D.sync(two, clear)
    assert D.get(survivor) |> elem(0) == %{{"n", <<>>, 2} => "8"}
    {:ok, joined} = D.combine(token, D.context(b))
    assert joined == D.context(two)
    {:ok, _, removed} = D.clear(s, joined)
    assert {:ok, ^removed} = D.sync(survivor, removed)
  end

  test "invalid capabilities and noncanonical queries are rejected at the public boundary", %{
    w: w,
    s: s,
    blank: blank
  } do
    for mode <- [:exact, :sparse] do
      {:ok, _, record, _} = D.put(w, s, blank, "x", mode)
      refute D.contains?(record, {"n", <<0::1>>, 1})
    end

    assert {:error, _} = D.get(blank)
    assert {:error, _} = D.context(w)
    assert {:error, _} = D.blind(blank)
    assert {:error, _} = Clock.peek(blank)
    assert {:error, _} = Clock.height(s, <<>>)
    refute Clock.seen?(%{namespace: "n", tree: 1}, {"n", <<>>, 1})
    refute Clock.leq?(%{namespace: "n", tree: 0}, w)
  end

  test "scope, authority, payload, stale dot and binding rejection", %{w: w, s: s, blank: blank} do
    {:ok, _, a, _} = D.put(w, s, blank, "x")
    {:ok, _, b, _} = D.put(w, s, blank, "y")
    assert {:error, :binding_conflict} = D.sync(a, b)
    assert {:error, :not_fresh} = D.put(w, a, blank, "x")
    assert {:error, :not_fresh} = D.put(w, s, D.context(a), "x")

    for {n, k, i} <- [{"other", "workers", "1"}, {"n", "log", "1"}, {"n", "workers", "2"}] do
      {:ok, other} = D.new(n, k, i)
      assert {:error, :scope} = D.sync(s, other)
      assert {:error, :scope} = D.clear(s, D.context(other))
      assert {:error, :scope} = D.combine(blank, D.context(other))
      assert {:error, :scope} = D.put(w, s, D.context(other), "x")
    end

    assert {:error, _} = D.put(Clock.peek(w), s, blank, "x")
    assert {:error, _} = D.put(w, s, blank, 8)
    assert {:error, _} = D.put(w, s, s, "x")
    assert {:error, _} = D.new("n", :bad, "1")
    assert {:error, _} = D.sync(s, blank)
  end
end

defmodule SurvivorTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D

  test "overlap, removals, conflicts and mixed pruning across live map sizes" do
    {:ok, empty} = D.new("n", "k", "i")
    {:ok, seed} = D.Clock.seed("n")

    for n <- [1, 30, 31, 32, 33, 34, 35, 128] do
      {packets, _} =
        Enum.map_reduce(1..(2 * n), seed, fn i, writer ->
          {:ok, next, _, a} = D.put(writer, empty, D.blind(empty), <<i::16>>)
          {:ok, ^next, _, b} = D.put(writer, empty, D.blind(empty), <<i::16>>, :sparse)
          {{a, b}, next}
        end)

      left = join(empty, Enum.map(packets, &elem(&1, 0)))
      odd = join(empty, Enum.map(Enum.take_every(packets, 2), &elem(&1, 1)))
      {:ok, removed, _} = D.clear(odd, D.context(odd))

      for {a, b} <- [{left, removed}, {removed, left}] do
        {:ok, merged} = D.sync(a, b)
        assert MapSet.size(merged.history.cloud) == n
        expected = Map.new(1..n, fn i -> {{"n", <<>>, 2 * i}, <<2 * i::16>>} end)
        assert elem(D.get(merged), 0) == expected
        assert {:ok, ^merged} = D.sync(merged, odd)
      end

      changed = %{odd | live: Map.put(odd.live, {"n", <<>>, 1}, "different")}

      for other <- [left, odd] do
        assert {:error, :binding_conflict} = D.sync(other, changed)
        assert {:error, :binding_conflict} = D.sync(changed, other)
      end
    end
  end

  defp join(s, packets) do
    Enum.reduce(packets, s, fn d, acc ->
      {:ok, next} = D.sync(acc, d)
      next
    end)
  end
end
