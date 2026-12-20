defmodule DITCSet.Image do
  @moduledoc false
  alias DITCSet.{History, Inputs, Lineage, Ownership, Region, Requests}

  def project(s),
    do:
      {{:ditcset_snapshot_v2, map_size(s.owners)}, map_size(s.requests),
       Ownership.project(Inputs.project(Requests.cold(%{s | lineage: nil, received: %{}})))}

  def load({tag, count, %{__struct__: DITCSet.Commit} = s})
      when is_map(s.heads) and map_size(s.requests) == count and is_binary(s.namespace) do
    state = if Map.has_key?(s, :checkpoints), do: s, else: upgrade(s)

    state =
      case tag do
        :ditcset_snapshot_v1 ->
          state
          |> Map.put(:received, %{})
          |> Map.put(:shares, %{})
          |> Map.put(:values, %{})
          |> Map.put(:anchors, nil)

        {:ditcset_snapshot_v2, _} when is_map_key(state, :shares) ->
          state

        _ ->
          throw(:invalid)
      end

    state =
      state |> Map.put_new(:previous, %{}) |> Map.put_new(:journal, nil) |> Map.put(:lineage, nil)

    with :ok <- Requests.check_index(state),
         {:ok, values} <- Inputs.load(state),
         {:ok, decoded} <- Ownership.load(values),
         :ok <- check_owners(tag, decoded),
         loaded = Lineage.rebuild(rebuild(decoded)),
         :ok <- DITCSet.Dependencies.check(loaded),
         do: {:ok, index_receives(loaded)}
  rescue
    _ in [KeyError, ArgumentError, FunctionClauseError, MatchError, BadMapError] ->
      {:error, :indeterminate}
  catch
    :invalid -> {:error, :indeterminate}
  end

  def load(_), do: {:error, :indeterminate}

  defp check_owners(:ditcset_snapshot_v1, _), do: :ok
  defp check_owners({_, n}, s) when map_size(s.owners) == n and n > 0, do: :ok
  defp check_owners(_, _), do: {:error, :indeterminate}

  # Preserve each original supplier key, including earlier equal values
  # from a legacy alternating stream. Never repair an absent supplier.
  defp index_receives(s), do: if(DITCSet.Dependencies.complete?(s), do: s, else: receive_index(s))

  defp receive_index(s) do
    index =
      :maps.fold(
        fn
          {:ownership, who, _} = key, {{:receive, _, %{tree: t} = snap}, _}, acc
          when is_tuple(t) ->
            case acc do
              %{{^who, ^snap} => _} -> Map.put(acc, {:legacy, key}, true)
              _ -> Map.put(acc, {who, snap}, key)
            end

          _, _, acc ->
            acc
        end,
        %{},
        s.requests
      )

    %{s | received: index}
  end

  # Only materialized records can have more than one live value.
  # Recompute live indexes from primary bindings when loading an image.
  defp rebuild(state) do
    records =
      :maps.fold(
        fn
          key, %{live: live, history: %{region: region}} = rec, acc
          when (map_size(live) > 32 and region != {0, []}) or
                 is_map_key(rec.positions, :origin_mass) or is_tuple(rec.removed) ->
            Map.put(acc, key, DITCSet.record(rec.scope, rec.history, live))

          _, _, acc ->
            acc
        end,
        state.records,
        state.records
      )

    %{state | records: records}
  end

  # Original private v1 used rank-based 128-run blocks and no secondary
  # point indexes. Visit every persisted copy, including standalone bases
  # and the sparse additions that are not inside a record.
  defp upgrade(s) do
    s
    |> Map.put(:checkpoints, %{})
    |> Map.put(:received, %{})
    |> Map.update!(:heads, &upgrade_values/1)
    |> Map.update!(:records, &upgrade_values/1)
    |> Map.update!(:requests, &upgrade_requests/1)
  end

  defp upgrade_requests(m),
    do: Map.new(m, fn {k, v} -> {Requests.storage_key(k), upgrade_term(v)} end)

  defp upgrade_values(m), do: Map.new(m, fn {k, v} -> {k, upgrade_term(v)} end)

  defp upgrade_term(%History{} = h) do
    %{
      History.with_cloud(%History{}, MapSet.new(h.cloud, &History.key/1))
      | region: region(h.region)
    }
  end

  defp upgrade_term(%DITCSet{} = r) do
    DITCSet.record(r.scope, upgrade_term(r.history), r.live)
  end

  defp upgrade_term(%{history: _} = t), do: Map.update!(t, :history, &upgrade_term/1)
  defp upgrade_term(%{effect: _} = t), do: Map.update!(t, :effect, &upgrade_term/1)

  defp upgrade_term({key, fp, o, joined, n, prefix}) when is_map(prefix) do
    {Requests.storage_key(key), upgrade_term(fp), upgrade_term(o), upgrade_term(joined), n,
     Map.new(prefix, fn {k, v} -> {Requests.storage_key(k), v} end)}
  end

  defp upgrade_term({{n, _, _}, _, _} = key) when is_binary(n), do: Requests.storage_key(key)

  defp upgrade_term({kind, parent, dot, v, [{n, r}]})
       when kind in [:exact, :blind] and byte_size(n) > 64,
       do: {kind, upgrade_term(parent), History.key(dot), v, r}

  defp upgrade_term({:sparse, parent, dot, v, [{n, r}], tree}) when byte_size(n) > 64,
    do: {:sparse, upgrade_term(parent), History.key(dot), v, r, region(tree)}

  defp upgrade_term({:sparse, parent, dot, v, revs, tree}),
    do: {:sparse, upgrade_term(parent), dot, v, revs, region(tree)}

  defp upgrade_term(t) when is_tuple(t),
    do: t |> Tuple.to_list() |> Enum.map(&upgrade_term/1) |> List.to_tuple()

  defp upgrade_term(t), do: t

  defp region({n, blocks}) when is_integer(n) and is_map(blocks) do
    entries = Enum.flat_map(0..(map_size(blocks) - 1), &Tuple.to_list(Map.fetch!(blocks, &1)))
    Region.from_entries(n, entries)
  end

  defp region({n, _} = t) when is_integer(n), do: t
  defp region({l, r}), do: {region(l), region(r)}
  defp region({cover, l, r}), do: {region(cover), region(l), region(r)}
end
