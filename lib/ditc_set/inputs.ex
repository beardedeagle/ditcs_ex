defmodule DITCSet.Inputs do
  @moduledoc false
  alias DITCSet.{History, Requests, Tree}

  # A value edge encodes a client read plus an actual addition. It is
  # independent of the receipt's joined parent. The previous addition is
  # only a candidate. Exact equality of the whole scoped input is required.
  def store(s, prior, key, scope, entry) do
    old = Map.get(prior.heads, scope)
    {s, row} = compress(s, key, entry, old, scope)
    previous = remember(s.previous, scope, old, entry)
    save(%{s | previous: previous}, prior, key, row, row)
  end

  def save(s, prior, key, row, projected) do
    requests = Map.put(prior.requests, key, row)

    journal =
      case prior.journal do
        {r, encoded} when r === prior.requests -> {requests, Map.put(encoded, key, projected)}
        _ when row !== projected -> {requests, Map.put(prior.requests, key, projected)}
        _ -> nil
      end

    %{s | requests: requests, journal: journal}
  end

  defp remember(prev, scope, {_, {:put, _, _, :exact}, o, _, _, _}, entry)
       when elem(entry, 0) == :blind or is_struct(elem(entry, 1), History) do
    [dot] = Map.keys(o.effect.live)
    Map.put(prev, scope, History.key(dot))
  end

  defp remember(prev, scope, _, _), do: Map.delete(prev, scope)

  defp compress(
         s,
         key,
         {:exact, %History{} = h, _, _, _} = entry,
         {parent, fp, _, _, _, _},
         scope
       ) do
    input = elem(fp, 1).history
    size = MapSet.size(h.cloud)

    with %{^scope => dot} <- s.previous,
         true <- size == MapSet.size(input.cloud) + 1,
         {:ok, source} <- supplier(input, parent, s),
         ^h <- History.add_dot(input, dot) do
      values = Map.put(s.values, key, {source, dot, size})
      roots = anchor(roots(s), key, h, size)
      {%{s | values: values, anchors: {values, roots}}, put_elem(entry, 1, {:value, key})}
    else
      _ when size > 0 and h.region == {0, []} ->
        # A new immutable input segment starts here. The base occurs
        # once in the value table, never as a borrowed joined receipt.
        values = Map.put(s.values, key, {:base, h, size})
        {%{s | values: values, anchors: {values, roots(s)}}, put_elem(entry, 1, {:value, key})}

      _ ->
        {s, entry}
    end
  end

  defp compress(s, _, entry, _, _), do: {s, entry}
  defp supplier(h, _, _) when h == %History{}, do: {:ok, :empty}

  defp supplier(_, parent, %{values: values, anchors: {values, _}})
       when is_map_key(values, parent),
       do: {:ok, parent}

  defp supplier(_, _, _), do: nil

  # Persistent anchors are optional. A chain of length n keeps O(sqrt n)
  # anchors, with at most O(sqrt n) additions between them. Their actual
  # value rows are independent of the survival of any prior receipt.
  defp anchor(roots, key, h, size) do
    span = Bitwise.bsl(1, div(width(size), 2))
    if rem(size, span) == 0, do: Map.put(roots, key, h), else: roots
  end

  defp width(0), do: 0
  defp width(n), do: 1 + width(div(n, 2))

  defp roots(%{values: values, anchors: {values, roots}}), do: roots
  defp roots(_), do: %{}

  def view(%{values: values, requests: rows}) when map_size(values) == 0, do: rows
  def view(s), do: Map.put(s.requests, :inputs, {s.values, roots(s)})

  def fetch(%{inputs: {values, roots}}, key), do: fetch(key, values, roots, map_size(values))
  def fetch(_, _), do: {:error, :indeterminate}

  defp fetch(:empty, _, _, _), do: {:ok, %History{cloud: MapSet.new()}}
  defp fetch(_, _, _, 0), do: {:error, :indeterminate}

  defp fetch(key, values, roots, left) do
    case roots do
      %{^key => h} ->
        {:ok, h}

      _ ->
        with %{^key => {parent, dot, _}} when parent != :base <- values,
             {:ok, h} <- fetch(parent, values, roots, left - 1) do
          {:ok, History.add_dot(h, dot)}
        else
          %{^key => {:base, %History{} = base, _}} -> {:ok, base}
          _ -> {:error, :indeterminate}
        end
    end
  end

  def project(%{requests: r, journal: {r, encoded}} = s),
    do: %{s | requests: encoded, journal: :encoded, anchors: nil}

  def project(%{journal: nil} = s), do: %{s | anchors: nil}
  def project(s), do: %{s | journal: :invalid}

  def load(%{journal: :encoded, requests: rows} = s),
    do: load_values(%{s | journal: {rows, rows}})

  def load(%{journal: nil} = s), do: load_values(s)
  def load(_), do: {:error, :indeterminate}

  defp load_values(%{values: values, anchors: nil} = s) when map_size(values) == 0, do: {:ok, s}

  defp load_values(%{values: values, anchors: nil} = s)
       when map_size(values) <= map_size(s.requests) do
    {_, roots} =
      :maps.fold(
        fn key, _, acc -> expand(key, s, acc, map_size(values)) end,
        {%{:empty => %History{cloud: MapSet.new()}}, %{}},
        values
      )

    {:ok, %{s | anchors: {values, roots}}}
  end

  defp load_values(_), do: {:error, :indeterminate}

  defp expand(key, _, {memo, _} = acc, _) when is_map_key(memo, key), do: acc
  defp expand(_, _, _, 0), do: throw(:invalid)

  defp expand(key, s, acc, left) do
    {source, dot, size} = Map.fetch!(s.values, key)
    {:exact, {:value, ^key}, _, _, _} = Map.fetch!(s.requests, key)
    scope = Requests.domain(key, s.namespace)

    true = is_tuple(scope)
    expand_value(source, dot, size, key, scope, s, acc, left)
  end

  defp expand_value(:base, %History{region: {0, []}} = input, size, key, _, s, {memo, roots}, _) do
    true = size > 0 and MapSet.size(input.cloud) == size
    Enum.each(input.cloud, &verify_dot(%History{}, &1, s.namespace))
    true = DITCSet.Positions.new(input.cloud) == input.positions
    {Map.put(memo, key, input), roots}
  end

  defp expand_value(source, dot, size, key, scope, s, acc, left) do
    unless source == :empty or Requests.scoped?(source, scope), do: throw(:invalid)

    {memo, roots} = expand(source, s, acc, left - 1)
    input = Map.fetch!(memo, source)
    verify_dot(input, dot, s.namespace)
    if size != MapSet.size(input.cloud) + 1, do: throw(:invalid)
    h = History.add_dot(input, dot)
    {Map.put(memo, key, h), anchor(roots, key, h, size)}
  end

  defp verify_dot(input, {_, x, h} = dot, n) when is_bitstring(x) and is_integer(h) and h > 0 do
    unless History.key({n, x, h}) == dot and Tree.point?(x) and not History.contains?(input, dot),
      do: throw(:invalid)
  end

  defp verify_dot(_, _, _), do: throw(:invalid)
end
