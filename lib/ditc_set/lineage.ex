defmodule DITCSet.Lineage do
  @moduledoc false
  alias DITCSet.{History, Requests}

  # A proof binds the immutable ledger, not a materialization. Even
  # when a new head is unrelated, older verified segments remain usable.
  def advance(s, prior, scope, key, outcome) do
    entry = Map.fetch!(s.requests, key)
    paths = paths(prior)
    {_, _, roots, _, _} = Map.get(paths, scope, {nil, nil, %{}, 0, false})
    head = Map.fetch!(s.heads, scope)
    input = input_history(entry, head, Map.get(prior.heads, scope))
    roots = extend(roots, key, entry, input, s.requests)
    bind(s, install(paths, roots, scope, key, outcome.effect, entry))
  end

  defp input_history({:blind, _, _, _, _}, _, {_, _, o, joined, _, _}),
    do: joined || o.effect.history

  defp input_history(_, {_, fp, _, _, _, _}, _), do: elem(fp, 1).history

  def rebind(s, prior), do: bind(s, paths(prior))
  defp paths(%{requests: r, lineage: {r, paths}}), do: paths
  defp paths(_), do: %{}
  defp bind(s, paths) when map_size(paths) == 0, do: %{s | lineage: nil}
  defp bind(s, paths), do: %{s | lineage: {s.requests, paths}}

  defp install(paths, roots, _, _, _, _) when map_size(roots) == 0, do: paths

  defp install(paths, roots, scope, key, effect, entry) do
    depth =
      case roots do
        %{^key => {step, left, _}} -> div(step * (step + 1), 2) - left
        _ -> 0
      end

    # A resolving PUT or clear absorbs only the chain that it read.
    # A branch or a blind head needs normal reconciliation.
    absorbs = depth == map_size(roots) and elem(entry, 0) != :blind
    Map.put(paths, scope, {key, if(depth > 0, do: effect), roots, depth, absorbs})
  end

  # Direct inputs have no ancestry to prove. Start indexing only when
  # another receipt actually needs the input and its associated effect.
  defp extend(roots, key, entry, input, rows)
       when elem(entry, 0) in [:exact, :blind, :clear] and
              (is_binary(elem(entry, 1)) or tuple_size(elem(entry, 1)) == 3) do
    parent = elem(entry, 1)

    case roots do
      %{^parent => {step, left, _}} ->
        keep(roots, step, left, key, input)

      _ ->
        case rows do
          %{^parent => row}
          when elem(row, 0) in [:exact, :clear] and is_struct(elem(row, 1), History) ->
            roots = Map.put(roots, parent, {2, 2, elem(row, 1)})
            keep(roots, 2, 2, key, input)

          _ ->
            roots
        end
    end
  end

  defp extend(roots, _, _, _, _), do: roots

  # Anchors at triangular depths give O(sqrt(d)) additions on a path
  # of length d. Branches inherit the parent's countdown independently.
  defp keep(roots, step, 1, key, h), do: Map.put(roots, key, {step + 1, step + 1, h})
  defp keep(roots, step, left, key, _), do: Map.put(roots, key, {step, left - 1, :link})

  def rebuild(s) do
    by_scope = rebuild_scopes(s)

    paths =
      Enum.reduce(s.heads, %{}, fn {scope, {key, fp, o, _, _, _}}, paths ->
        roots = Map.get(by_scope, scope, %{})
        entry = Map.fetch!(s.requests, key)
        ^scope = Requests.domain(key, s.namespace)
        input = head_input(s, roots, key, entry)
        {:ok, {^fp, ^o}} = Requests.unpack(scope, entry, input)

        current = Map.get(s.records, scope)
        effect = if current === o.effect, do: current, else: o.effect
        install(paths, roots, scope, key, effect, entry)
      end)

    bind(s, paths)
  end

  # A blind link supplies joined history. Its client read is always empty.
  defp head_input(s, roots, key, entry) when is_map_key(roots, key) and elem(entry, 0) != :blind,
    do: context(roots, s.requests, key, map_size(roots))

  defp head_input(s, _, _, entry) do
    {:ok, input} = Requests.restore_input(s, entry)
    input
  end

  # A terminating path as long as the ledger visits each key once.
  # Fold it in issuance order without retaining every intermediate map.
  defp rebuild_scopes(%{heads: heads, requests: rows} = s) when map_size(heads) == 1 do
    [{scope, {key, _, _, _, _, _}}] = Map.to_list(heads)

    case chain(rows, scope, key, map_size(rows), []) do
      :other -> forest(s)
      roots -> %{scope => roots}
    end
  end

  defp rebuild_scopes(s), do: forest(s)
  defp forest(s), do: elem(:maps.fold(&visit(&1, &2, &3, s), {%{}, %{}}, s.requests), 1)

  defp chain(rows, _, %History{} = input, 0, entries) do
    {roots, _} =
      Enum.reduce(entries, {%{}, input}, fn {key, row}, {roots, h} ->
        {extend(roots, key, row, h, rows), addition(row, h)}
      end)

    roots
  end

  defp chain(rows, scope, key, left, entries) when left > 0 do
    case rows do
      %{^key => row} when elem(row, 0) in [:exact, :blind, :clear] ->
        true = Requests.scoped?(key, scope)
        chain(rows, scope, elem(row, 1), left - 1, [{key, row} | entries])

      _ ->
        :other
    end
  end

  defp chain(_, _, _, _, _), do: :other

  defp visit(key, row, acc, s) when elem(row, 0) in [:exact, :blind, :clear] do
    scope = Requests.domain(key, s.namespace)
    true = is_tuple(scope)
    build(key, scope, acc, s.requests, map_size(s.requests))
  end

  defp visit(_, _, acc, _), do: acc

  defp build(key, _, {memo, _} = acc, _, _) when is_map_key(memo, key), do: acc
  defp build(_, _, _, _, 0), do: throw(:invalid)

  defp build(key, scope, {memo, paths}, rows, left) do
    row = Map.fetch!(rows, key)
    parent = elem(row, 1)
    start = {Map.put(memo, key, :visiting), paths}

    {input, {memo, paths}} =
      cond do
        is_struct(parent, History) ->
          {parent, start}

        Requests.scoped?(parent, scope) and
            elem(Map.fetch!(rows, parent), 0) in [:exact, :blind, :clear] ->
          {known, _} = acc = build(parent, scope, start, rows, left - 1)
          {Map.fetch!(known, parent), acc}

        true ->
          {nil, start}
      end

    case input do
      :visiting ->
        throw(:invalid)

      nil ->
        {Map.put(memo, key, nil), paths}

      _ ->
        roots = extend(Map.get(paths, scope, %{}), key, row, input, rows)
        history = addition(row, input)
        {Map.put(memo, key, history), Map.put(paths, scope, roots)}
    end
  end

  defp addition({:clear, _}, input), do: input

  defp addition({_, _, dot, _, _}, input) do
    if History.contains?(input, dot), do: throw(:invalid)
    History.add_dot(input, dot)
  end

  defp context(roots, requests, key, left) when left > 0 do
    case Map.fetch!(roots, key) do
      {_, _, %History{} = h} ->
        h

      {_, _, :link} ->
        parent = elem(Map.fetch!(requests, key), 1)
        h = context(roots, requests, parent, left - 1)

        case Map.fetch!(requests, parent) do
          {:clear, _} -> h
          {_, _, dot, _, _} -> History.add_dot(h, dot)
        end
    end
  end

  # Detached copies take the verified general route rather than comparing
  # every unrelated request. Identity alone never grants a receipt.
  defp shared?(%{requests: r, lineage: {bound, _}}) do
    not :erlang.function_exported(:erts_debug, :same, 2) or :erts_debug.same(r, bound)
  end

  def lookup(%{lineage: nil}, _), do: :miss

  def lookup(s, {{n, _, _} = scope, _, _} = id) when n == s.namespace do
    key = Requests.storage_key(id)

    with %{^key => entry} when elem(entry, 0) in [:exact, :clear, :blind] <- s.requests,
         true <- shared?(s),
         %{^scope => {head, last, roots, _, absorbs}} <- paths(s),
         true <- Map.has_key?(roots, key) do
      input =
        case entry do
          {:blind, _, _, _, _} -> %History{}
          {:exact, _, dot, _, _} when key == head -> History.drop_dot(last.history, dot)
          {:clear, _} when key == head -> last.history
          _ -> context(roots, s.requests, key, map_size(roots))
        end

      {:ok, receipt} = Requests.unpack(scope, entry, input)

      if absorbs and Map.get(s.records, scope) === last,
        do: {:absorbed, receipt},
        else: {:ok, receipt}
    else
      _ -> :miss
    end
  end

  def lookup(_, _), do: :miss
end
