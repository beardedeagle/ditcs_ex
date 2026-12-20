defmodule CounterexampleTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.Clock

  test "14.1 equal aggregates cannot recover survivor-only histories" do
    {:ok, w} = Clock.seed("n")
    {:ok, s} = D.new("n", "k", "i")
    blind = D.blind(s)
    {:ok, w, x, _} = D.put(w, s, blind, "x")
    read = D.context(x)

    [first, second] =
      for {a, b} <- [{read, blind}, {blind, read}] do
        {:ok, w, xa, _} = D.put(w, x, a, "a")
        {:ok, _, final, delta} = D.put(w, xa, b, "b")
        {final, D.context(xa), D.context(delta)}
      end

    assert {final, saved, past1} = first
    assert {^final, ^saved, past2} = second
    assert {live, _} = D.get(final)
    assert Enum.sort(Map.values(live)) == ["a", "b"]
    assert Enum.reject(Map.keys(live), &D.contains?(saved, &1)) == [{"n", <<>>, 3}]
    refute D.contains?(past1, {"n", <<>>, 1})
    assert D.contains?(past2, {"n", <<>>, 1})
  end

  test "14.2 position subtraction invents 2 and loses 1" do
    {:ok, w} = Clock.seed("n")
    {:ok, l, r} = Clock.fork(w)
    {:ok, s} = D.new("n", "k", "i")
    blind = D.blind(s)
    {:ok, l, s, _} = D.put(l, s, blind, "a")

    {r, s} =
      Enum.reduce(1..3, {r, s}, fn _, {w, s} ->
        {:ok, w, s, _} = D.put(w, s, blind, "b")
        {w, s}
      end)

    {:ok, w} = Clock.join(l, r)
    {:ok, _, s, _} = D.put(w, s, blind, "c")
    {live, _} = D.get(s)
    heights = for {{"n", <<>>, h}, _} <- live, do: h
    assert Enum.sort(heights) == [1, 3]
    assert Enum.max(heights) - 1 == 2
    refute D.contains?(s, {"n", <<>>, 2})
  end
end
