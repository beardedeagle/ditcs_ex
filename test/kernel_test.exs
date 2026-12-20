defmodule KernelTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D

  @tag :extended
  @tag timeout: 120_000
  test "section 26 all five-write orders and pairs of complete histories" do
    {:ok, w} = D.Clock.seed("order")
    {:ok, s} = D.new("order", "k", "i")
    assert extend(w, %{MapSet.new() => s}, %{}, 1) == {357, 70_142}
  end

  # Each possible client read is an ideal of the current issue order.
  defp extend(w, states, pasts, id) when id <= 5 do
    Enum.reduce(states, {0, 0}, fn {past, read}, {orders, pairs} ->
      mode = if rem(id, 2) == 0, do: :sparse, else: :exact
      {:ok, next, _, delta} = D.put(w, read, D.context(read), <<id>>, mode)
      [dot] = Map.keys(elem(D.get(delta), 0))

      more =
        for {history, s} <- states, MapSet.subset?(past, history), into: states do
          {:ok, merged} = D.sync(s, delta)
          {MapSet.put(history, id), merged}
        end

      {n, m} = extend(next, more, Map.put(pasts, id, {dot, past}), id + 1)
      {orders + n, pairs + m}
    end)
  end

  defp extend(_, states, pasts, 6) do
    for {left, a} <- states, {right, b} <- states do
      history = MapSet.union(left, right)

      dominated =
        Enum.reduce(history, MapSet.new(), fn id, set ->
          MapSet.union(set, elem(Map.fetch!(pasts, id), 1))
        end)

      expected =
        Map.new(MapSet.difference(history, dominated), fn id ->
          {elem(Map.fetch!(pasts, id), 0), <<id>>}
        end)

      {:ok, s} = D.sync(a, b)
      {actual, token} = D.get(s)
      assert actual == expected, inspect({left, right, pasts})

      for {id, {dot, _}} <- pasts do
        assert D.contains?(token, dot) == MapSet.member?(history, id),
               inspect({left, right, pasts})
      end
    end

    {1, map_size(states) * map_size(states)}
  end
end
