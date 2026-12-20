defmodule DITCSet.Positions do
  @moduledoc false
  alias DITCSet.Region
  # Secondary access path for small interval queries. Zero is implicit
  # and is always probed in the primary set. All other points are explicit.
  # This is part of the immutable representation, never supplied on wire.
  @typep points :: nil | bitstring() | {points(), points()}
  @type t :: %{optional(pos_integer()) => points()}

  def from_live(live) when map_size(live) == 0, do: %{}

  def from_live(live) when map_size(live) == 1 do
    [dot] = Map.keys(live)
    put(%{}, dot)
  end

  def from_live(live), do: new(Map.keys(live))
  def new(dots), do: Enum.reduce(dots, %{}, &put(&2, &1))
  def put(index, {_, <<>>, _}), do: index
  def put(index, {_, x, h}), do: Map.update(index, h, x, &insert(&1, x, 0))

  # Keep a single point inline. Split only where multiple points share a
  # height. Coordinates continue with zeros after their canonical endpoint.
  defp insert(nil, x, _), do: x
  defp insert(x, x, _), do: x

  defp insert(other, x, i) when is_bitstring(other) do
    separate(other, x, i)
  end

  defp insert(pair, x, i) do
    side = bit(x, i)
    put_elem(pair, side, insert(elem(pair, side), x, i + 1))
  end

  # The two canonical coordinates are already known to differ. Comparing
  # whole bitstrings again at every common bit would square their width.
  defp separate(a, b, i) do
    case {bit(a, i), bit(b, i)} do
      {0, 1} -> {a, b}
      {1, 0} -> {b, a}
      {0, 0} -> {separate(a, b, i + 1), nil}
      {1, 1} -> {nil, separate(a, b, i + 1)}
    end
  end

  defp bit(x, i) when i >= bit_size(x), do: 0

  defp bit(x, i) do
    <<_::size(^i), side::1, _::bitstring>> = x
    side
  end

  def delete(index, {_, <<>>, _}), do: index

  def delete(index, {_, x, h}) do
    case remove(Map.fetch!(index, h), x, 0) do
      nil -> Map.delete(index, h)
      updated -> Map.put(index, h, updated)
    end
  end

  defp remove(x, x, _), do: nil

  defp remove(pair, x, i) do
    side = bit(x, i)

    case put_elem(pair, side, remove(elem(pair, side), x, i + 1)) do
      {nil, y} when is_bitstring(y) -> y
      {y, nil} when is_bitstring(y) -> y
      next -> next
    end
  end

  def union(a, b) when map_size(a) == 0, do: b
  def union(a, b) when map_size(b) == 0, do: a
  def union(a, b), do: Map.merge(a, b, fn _, l, r -> merge(l, r, 0) end)
  defp merge(nil, r, _), do: r
  defp merge(l, nil, _), do: l
  defp merge(x, y, i) when is_bitstring(x), do: insert(y, x, i)
  defp merge(x, y, i) when is_bitstring(y), do: insert(x, y, i)
  defp merge({a, b}, {c, d}, i), do: {merge(a, c, i + 1), merge(b, d, i + 1)}

  def candidates(index, n, h, region) do
    zero = [{n, <<>>, h}]

    case index do
      %{^h => points} -> collect(points, region, n, h, zero)
      _ -> zero
    end
  end

  defp collect(nil, _, _, _, acc), do: acc
  defp collect(x, _, n, h, acc) when is_bitstring(x), do: [{n, x, h} | acc]

  defp collect(points, {:layer, _, l, r}, n, h, acc),
    do: collect(points, {l, r}, n, h, acc)

  defp collect({l, _}, {child, 0}, n, h, acc), do: collect(l, child, n, h, acc)
  defp collect({_, r}, {0, child}, n, h, acc), do: collect(r, child, n, h, acc)

  defp collect({l, _}, {child, {0, []}}, n, h, acc) when is_tuple(child),
    do: collect(l, child, n, h, acc)

  defp collect({_, r}, {{0, []}, child}, n, h, acc), do: collect(r, child, n, h, acc)
  defp collect({l, r}, leaf, n, h, acc), do: collect(l, leaf, n, h, collect(r, leaf, n, h, acc))

  # A sparse record can describe an enormous interval in a few bytes.
  # Check width and path length against the opposing set's work budget before
  # probing any heights. Each query must still be confirmed in the primary
  # history, including the implicit origin and compressed trie leaves.
  def bounded(index, ns, region, budget) do
    case plan(region, [], {budget, []}) do
      :broad ->
        :broad

      {_, spans} ->
        Enum.reduce(spans, [], fn {lo, hi, path}, acc ->
          probe(index, ns, path, lo, hi, acc)
        end)
    end
  end

  defp probe(_, _, _, h, hi, acc) when h > hi, do: acc

  defp probe(index, ns, path, h, hi, acc) do
    dots = subtree(Map.get(index, h), path, ns, h, [{ns, <<>>, h} | acc])
    probe(index, ns, path, h + 1, hi, dots)
  end

  defp plan(_, _, :broad), do: :broad
  defp plan({:band, _, _, pair}, path, state), do: plan(pair, path, state)
  defp plan({:columns, _, _, _}, _, _), do: :broad
  defp plan({:layer, _, _, _}, _, _), do: :broad
  defp plan({0, []}, _, state), do: state

  defp plan({base, _} = leaf, path, {budget, _} = state) when is_integer(base) do
    if base + Region.run_count(leaf) > budget,
      do: :broad,
      else: spans(Region.intervals(leaf), Enum.reverse(path), length(path) + 1, state)
  end

  defp plan({local, left, right}, path, state),
    do: plan({left, right}, path, plan(local, path, state))

  defp plan({left, right}, path, state) do
    state = plan(left, [0 | path], state)
    plan(right, [1 | path], state)
  end

  defp spans([], _, _, state), do: state

  defp spans([{lo, hi} | rest], path, cost, {budget, acc}) do
    left = budget - cost * (hi - lo + 1)
    if left < 0, do: :broad, else: spans(rest, path, cost, {left, [{lo, hi, path} | acc]})
  end

  defp subtree({l, _}, [0 | rest], ns, h, acc), do: subtree(l, rest, ns, h, acc)
  defp subtree({_, r}, [1 | rest], ns, h, acc), do: subtree(r, rest, ns, h, acc)
  defp subtree(points, _, ns, h, acc), do: collect(points, :all, ns, h, acc)
end
