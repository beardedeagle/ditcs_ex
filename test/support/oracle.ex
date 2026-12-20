defmodule Oracle do
  @moduledoc "An explicit add/remove oracle indexed by independent operation IDs."
  defstruct adds: MapSet.new(), removes: MapSet.new()

  def write(id, context), do: %__MODULE__{adds: MapSet.new([id]), removes: context}
  def clear(context), do: %__MODULE__{removes: context}

  def merge(a, b),
    do: %__MODULE__{
      adds: MapSet.union(a.adds, b.adds),
      removes: MapSet.union(a.removes, b.removes)
    }

  def history(o), do: MapSet.union(o.adds, o.removes)
  def live(o), do: MapSet.difference(o.adds, o.removes)

  # Independently evaluate absolute heights on the common refinement of
  # ownership, before and after. A changed cell must be fully owned.
  def footprint(id, before, later), do: cells(id, before, later, <<>>, 0, 0)

  defp cells(id, a, b, path, x, y) when is_integer(id) and is_integer(a) and is_integer(b) do
    first = x + a
    last = y + b
    true = first <= last
    true = first == last or id == 1
    if first == last, do: [], else: [{path, first + 1, last}]
  end

  defp cells(id, a, b, path, x, y) do
    {il, ir} = if is_tuple(id), do: id, else: {id, id}
    {p, al, ar} = halves(a)
    {q, bl, br} = halves(b)

    cells(il, al, bl, <<path::bitstring, 0::1>>, x + p, y + q) ++
      cells(ir, ar, br, <<path::bitstring, 1::1>>, x + p, y + q)
  end

  defp halves(n) when is_integer(n), do: {n, 0, 0}
  defp halves(t), do: t

  def point(path) do
    digits = for <<bit::1 <- path>>, do: bit
    bits = digits |> Enum.reverse() |> Enum.drop_while(&(&1 == 0)) |> Enum.reverse()
    for bit <- bits, into: <<>>, do: <<bit::1>>
  end
end
