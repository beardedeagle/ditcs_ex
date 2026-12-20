defmodule AllocationTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Clock, Tree}

  test "two-cell grammar checks every prefix through depth five" do
    # One owner can advance or split. A pair has four non-consuming choices and one join.
    {singles, pairs} = Enum.reduce(1..5, {1, 0}, fn _, {a, b} -> {a + b, a + 4 * b} end)
    assert enumerate(5) == singles + pairs
  end

  @tag :extended
  test "section 26 all seven-step paths and archived ID comparisons" do
    assert enumerate(7) == 9866
  end

  defp enumerate(depth) do
    {:ok, w} = Clock.seed("n")
    visit([{w, [0, 0], MapSet.new()}], [], [], depth, [])
  end

  defp visit(active, dots, archive, depth, path) do
    archive = active ++ archive

    for {w, heights, _} <- active do
      assert Tree.normalize(w.tree) == w.tree
      assert Tree.identity(w.id) == w.id
      assert [Clock.height(w, <<>>), Clock.height(w, <<1::1>>)] == heights
    end

    for i <- 0..1 do
      p = <<i::1>>
      [{_, h, _}] = Enum.filter(active, fn {w, _, _} -> Clock.owns?(w, p) end)
      assert Enum.at(h, i) == Enum.max(for {_, hs, _} <- active, do: Enum.at(hs, i))
    end

    if depth == 0 do
      for {w, _, ids} <- Enum.uniq(archive), {id, d} <- dots do
        assert Clock.seen?(w, d) == MapSet.member?(ids, id), inspect(Enum.reverse(path))
      end

      1
    else
      Enum.sum(
        for action <- choices(active) do
          {writers, next} = step(active, dots, action)
          visit(writers, next, archive, depth - 1, [action | path])
        end
      )
    end
  end

  defp choices([_]), do: [{:event, 0}, :fork]
  defp choices([_, _]), do: [{:event, 0}, {:event, 1}, {:peek, 0}, {:peek, 1}, :join]

  defp step([{w, h, ids}], dots, :fork) do
    {:ok, l, r} = Clock.fork(w)
    {[{l, h, ids}, {r, h, ids}], dots}
  end

  defp step([{a, x, i}, {b, y, j}], dots, :join) do
    {:ok, w} = Clock.join(a, b)
    {[{w, Enum.zip_with(x, y, &max/2), MapSet.union(i, j)}], dots}
  end

  defp step(active, dots, {:peek, index}) do
    {a, x, i} = Enum.at(active, index)
    {b, y, j} = Enum.at(active, 1 - index)
    {:ok, w} = Clock.observe(a, Clock.peek(b))
    {List.replace_at(active, index, {w, Enum.zip_with(x, y, &max/2), MapSet.union(i, j)}), dots}
  end

  defp step(active, dots, {:event, index}) do
    {w, [a, b] = h, ids} = Enum.at(active, index)

    {next, point, ranges} =
      cond do
        length(active) == 1 and a == b -> {[a + 1, b + 1], <<>>, [{<<>>, a + 1, a + 1}]}
        length(active) == 1 and a > b -> {[a, a], <<1::1>>, [{<<1::1>>, b + 1, a}]}
        length(active) == 1 -> {[b, b], <<>>, [{<<0::1>>, a + 1, b}]}
        index == 0 -> {[max(a + 1, b), b], <<>>, [{<<0::1>>, a + 1, max(a + 1, b)}]}
        true -> {[a, max(a, b + 1)], <<1::1>>, [{<<1::1>>, b + 1, max(a, b + 1)}]}
      end

    dot = {"n", point, Enum.max(next)}
    assert {:ok, writer, ^dot, ^ranges} = Clock.event(w)
    assert Enum.zip_with(next, h, &>=/2) |> Enum.all?()
    assert next != h
    id = length(dots)
    {List.replace_at(active, index, {writer, next, MapSet.put(ids, id)}), [{id, dot} | dots]}
  end
end
