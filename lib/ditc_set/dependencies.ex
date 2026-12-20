defmodule DITCSet.Dependencies do
  @moduledoc false
  alias DITCSet.Commit.Outcome
  alias DITCSet.{History, Requests}

  # Imported links are untrusted until every edge terminates in a value
  # of the right domain. Mark on entry, complete on return. Shared parents
  # are validated once across the whole image.
  # A rebuilt path contains only distinct keys visited in this exact
  # ledger and scope. If it covers every row, no second DFS is needed.
  def complete?(%{requests: rows, lineage: {rows, paths}}) when map_size(paths) == 1 do
    [{_, _, proof, _, _}] = Map.values(paths)
    map_size(proof) == map_size(rows)
  end

  def complete?(_), do: false

  def check(s), do: if(complete?(s), do: :ok, else: validate(s))

  defp validate(s) do
    :maps.fold(fn key, row, seen -> check_row(s, key, row, seen) end, %{}, s.requests)
    :ok
  catch
    :invalid -> {:error, :indeterminate}
  end

  defp check_row(
         s,
         {:ownership, caller, _},
         {:receive, {:ownership, caller, _} = source, _, _},
         seen
       ) do
    case Map.get(s.requests, source) do
      {{:receive, _, %DITCSet.Clock.Snapshot{namespace: n}}, %Outcome{}} when n == s.namespace ->
        seen

      _ ->
        throw(:invalid)
    end
  end

  defp check_row(_, {:ownership, _, _}, {cmd, %Outcome{}}, seen) when is_tuple(cmd), do: seen
  defp check_row(_, {:ownership, _, _}, _, _), do: throw(:invalid)

  defp check_row(s, key, {:exact, {:value, key}, _, _, _}, seen) do
    if not Map.has_key?(s.values, key), do: throw(:invalid)
    seen
  end

  defp check_row(_, _, {:exact, {:value, _}, _, _, _}, _), do: throw(:invalid)

  defp check_row(s, key, _, seen) do
    scope = Requests.domain(key, s.namespace)
    if is_nil(scope), do: throw(:invalid)
    follow(key, s.requests, scope, seen)
  end

  defp follow({:value, key}, rows, scope, seen) do
    unless Requests.scoped?(key, scope) and
             match?({:exact, {:value, ^key}, _, _, _}, Map.get(rows, key)),
           do: throw(:invalid)

    seen
  end

  defp follow(%History{}, _, _, seen), do: seen
  defp follow(:empty, _, _, seen), do: seen

  defp follow({:base, key}, rows, scope, seen) do
    case Map.get(rows, key) do
      row when is_struct(elem(row, 1), History) -> follow(key, rows, scope, seen)
      _ -> throw(:invalid)
    end
  end

  defp follow({:joined, key, source}, rows, scope, seen) do
    seen = follow(key, rows, scope, seen)
    follow(source, rows, scope, seen)
  end

  defp follow(key, rows, scope, seen) do
    case seen do
      %{^key => ^scope} ->
        seen

      %{^key => _} ->
        throw(:invalid)

      _ ->
        unless Requests.scoped?(key, scope), do: throw(:invalid)
        checked = dependencies(Map.get(rows, key), rows, scope, Map.put(seen, key, :checking))
        Map.put(checked, key, scope)
    end
  end

  defp dependencies({_, %Outcome{effect: %DITCSet{scope: scope}}}, _, scope, seen), do: seen
  defp dependencies({:prefix, _, _, _, _, _}, _, _, seen), do: seen
  defp dependencies({:clear, parent}, rows, scope, seen), do: follow(parent, rows, scope, seen)

  defp dependencies({kind, parent, _, _, _}, rows, scope, seen) when kind in [:blind, :exact],
    do: follow(parent, rows, scope, seen)

  defp dependencies({:sparse, parent, _, _, _, _}, rows, scope, seen),
    do: follow(parent, rows, scope, seen)

  defp dependencies(_, _, _, _), do: throw(:invalid)
end
