defmodule DITCSet.Requests do
  @moduledoc false
  alias DITCSet.Commit.Outcome
  alias DITCSet.{History, Inputs, Lineage, Region, Token}

  # One length-delimited key for short fields. Keep the original tuple
  # when the combined key would exceed 64 bytes to bound copying.
  def storage_key({{n, k, i}, caller, id})
      when is_binary(n) and is_binary(k) and is_binary(i) and is_binary(caller) and
             is_binary(id) and
             byte_size(n) + byte_size(k) + byte_size(i) + byte_size(caller) + byte_size(id) <= 60 do
    <<byte_size(n), n::binary, byte_size(k), k::binary, byte_size(i), i::binary,
      byte_size(caller), caller::binary, id::binary>>
  end

  def storage_key({{n, k, i}, who, id}) when byte_size(n) > 64, do: {{:local, k, i}, who, id}
  def storage_key(other), do: other

  def domain(
        <<a, n::binary-size(a), b, k::binary-size(b), c, i::binary-size(c), d, _::binary-size(d),
          _::binary>>,
        n
      ),
      do: {n, k, i}

  def domain({{:local, k, i}, _, _}, n) when byte_size(n) > 64, do: {n, k, i}
  def domain({{n, _, _} = scope, _, _}, n), do: scope
  def domain(_, _), do: nil
  def scoped?(key, {n, _, _} = scope), do: domain(key, n) == scope

  # Keep lifecycle decisions and constant-size prefix receipts directly.
  # A linked receipt adds exactly the issued dot or its real footprint.
  def store(s, {:ownership, caller, _} = key, {:receive, rev, %{tree: t} = snap} = fp, o, _, _)
      when is_tuple(t) do
    # Full map keys compare the caller and complete immutable input,
    # including after detachment and in the presence of a hash collision.
    case Map.get(s.received, {caller, snap}) do
      nil ->
        save(%{s | received: Map.put(s.received, {caller, snap}, key)}, key, {fp, o})

      source ->
        save(s, key, {:receive, source, rev, o})
    end
  end

  def store(s, {:ownership, _, _} = key, {:fork, _, _} = fp, o, _, _),
    do: DITCSet.Ownership.fork(s, key, fp, o)

  def store(s, {:ownership, _, _} = key, {:transfer, _, _} = fp, o, _, _),
    do: DITCSet.Ownership.transfer(s, key, fp, o)

  def store(s, {:ownership, _, _} = key, fp, outcome, _, _), do: save(s, key, {fp, outcome})

  def store(s, {scope, _, _} = key, {:put, token, _, :sparse} = fp, outcome, region, before) do
    if prefix?(token.history) and prefix?(outcome.effect.history) and
         not Map.has_key?(s.heads, scope) do
      # Both covers are complete prefixes. Store their exact endpoints,
      # the real witness, payload and issued revision without record shells.
      {:sparse, _, dot, value, revs, _} = entry(nil, fp, outcome, region)
      {base, []} = token.history.region
      {last, []} = outcome.effect.history.region
      save(s, storage_key(key), {:prefix, base, last, dot, value, revs})
    else
      link(s, key, fp, outcome, region, before)
    end
  end

  def store(s, key, fp, outcome, region, before), do: link(s, key, fp, outcome, region, before)

  defp link(s, {scope, _, _} = key, fp, outcome, region, before) do
    key = storage_key(key)
    h = elem(fp, 1).history
    head = Map.get(s.heads, scope)
    {s, count, prefix} = checkpoint(s, scope, head)

    {parent, joined} =
      case {fp, head} do
        {{:clear, _}, _} when h == %History{} ->
          {h, nil}

        {{:put, _, _, _}, {parent, _, o, prior, _, _}} when h == %History{} ->
          previous = prior || o.effect.history

          planned =
            case before do
              %{^scope => %{history: ^previous}} -> Map.fetch!(s.records, scope).history
              _ -> History.union(previous, outcome.effect.history, elem(scope, 0))
            end

          {{:joined, parent, :empty}, planned}

        _ ->
          parents(s, scope, {elem(fp, 0), h}, head, Map.get(before, scope))
      end

    entry = entry(parent, fp, outcome, region)
    next = {key, fp, outcome, joined, count + 1, prefix}

    %{s | heads: Map.put(s.heads, scope, next)}
    |> Inputs.store(s, key, scope, entry)
    |> Lineage.advance(s, scope, key, outcome)
  end

  # The receipt starts at the client's read. A later current read may
  # instead need the joined supplier: that read plus *all* sibling writes.
  defp parents(_, _, {_, h}, nil, _), do: {h, nil}

  defp parents(s, scope, {kind, h}, {key, fp, o, joined, _, _}, before) do
    prior = joined || o.effect.history

    cond do
      prior === h ->
        {supplier(s, key, {kind, elem(fp, 0)}, joined, h), nil}

      repeated_read?(before, prior, h, elem(fp, 1).history) ->
        source = source(s, key)
        {{:joined, key, source}, Map.fetch!(s.records, scope).history}

      true ->
        {h, nil}
    end
  end

  defp supplier(_, _, _, _, h) when h == %History{}, do: h
  defp supplier(s, key, {:clear, :clear}, nil, _), do: source(s, key)
  defp supplier(_, key, _, _, _), do: key

  defp source(s, key) do
    case input(Map.fetch!(s.requests, key)) do
      %History{} = h when h != %History{} -> {:base, key}
      other -> other
    end
  end

  defp repeated_read?(%{history: prior}, prior, h, old) do
    old === h
  end

  defp repeated_read?(_, _, _, _), do: false

  defp input({:blind, _, _, _, _}), do: :empty

  defp input(entry) do
    case elem(entry, 1) do
      {:joined, _, source} -> source
      parent -> parent
    end
  end

  # Only an actual input supplier can be checkpointed. Keep the durable
  # directory current so projecting a cold image does not visit other keys.
  defp checkpoint(s, _, nil), do: {s, 0, %{}}

  defp checkpoint(s, scope, {key, fp, _, _, n, index}) do
    with true <- checkpoint?(n),
         {:ok, entry} <- Map.fetch(s.requests, key),
         id when is_binary(id) or tuple_size(id) == 3 <- input(entry) do
      slots = Map.get(s.checkpoints, scope, %{})
      hot = Map.put(s.checkpoints, scope, Map.put(slots, id, elem(fp, 1).history))
      {%{s | checkpoints: hot}, n, Map.put(index, id, :cold)}
    else
      _ -> {s, n, index}
    end
  end

  defp checkpoint?(n),
    do: n >= 32 and (power_of_two?(n) or (rem(n, 3) == 0 and power_of_two?(div(n, 3))))

  defp power_of_two?(n), do: Bitwise.band(n, n - 1) == 0

  defp save(s, key, entry), do: Inputs.save(s, s, key, entry, entry) |> Lineage.rebind(s)

  defp entry(parent, {:clear, _}, _, _), do: {:clear, parent}

  defp entry(parent, {:put, _, v, mode}, o, region) do
    [original] = Map.keys(o.effect.live)
    dot = History.key(original)
    revs = if original == dot, do: o.revisions, else: elem(hd(o.revisions), 1)

    case {mode, parent} do
      {:exact, {:joined, key, :empty}} -> {:blind, key, dot, v, revs}
      {:exact, _} -> {:exact, parent, dot, v, revs}
      {:sparse, _} -> {:sparse, parent, dot, v, revs, region}
    end
  end

  defp prefix?(%{region: {n, []}, cloud: cloud}) when is_integer(n), do: MapSet.size(cloud) == 0
  defp prefix?(_), do: false

  def cold(s), do: %{s | checkpoints: %{}}

  def check_index(%{checkpoints: slots} = s) when slots == %{} do
    if Enum.all?(s.heads, &available?(&1, s.requests)) and
         Enum.all?(s.received, &valid_input?(&1, s.requests)),
       do: :ok,
       else: {:error, :indeterminate}
  end

  def check_index(_), do: {:error, :indeterminate}

  defp valid_input?({{caller, snap}, {:ownership, caller, _} = key}, requests),
    do: match?({{:receive, _, ^snap}, %Outcome{}}, Map.get(requests, key))

  defp valid_input?({{:legacy, key}, true}, requests),
    do: match?({{:receive, _, _}, %Outcome{}}, Map.get(requests, key))

  defp valid_input?(_, _), do: false

  def supplier?(s, caller, snap, source) do
    Map.get(s.received, {caller, snap}) == source or Map.has_key?(s.received, {:legacy, source})
  end

  defp available?({_, {key, _, _, _, _, prefix}}, requests) when is_map(prefix) do
    Map.has_key?(requests, key) and
      Enum.all?(prefix, fn {id, slot} -> slot == :cold and Map.has_key?(requests, id) end)
  end

  defp available?(_, _), do: false

  def warm(s) do
    requests = Inputs.view(s)

    hot =
      for {scope, {_, _, _, _, _, prefix}} <- s.heads, map_size(prefix) > 0, into: %{} do
        {scope, Map.new(prefix, &materialize(&1, requests))}
      end

    {:ok, %{s | checkpoints: hot}}
  catch
    :indeterminate -> {:error, :indeterminate}
  end

  defp materialize({id, :cold}, requests) do
    case restore(requests, id, [], [], %{}) do
      {:ok, h} -> {id, h}
      {:error, :indeterminate} -> throw(:indeterminate)
    end
  end

  # The compact key is relative to this protected namespace only.
  def lookup(%{namespace: n}, {{other, _, _}, _, _}) when n != other, do: :error

  def lookup(s, {scope, _, _} = key) do
    key = storage_key(key)

    case s.requests do
      %{^key => {fp, %Outcome{}} = receipt} when is_tuple(fp) ->
        {:ok, receipt}

      %{^key => {:prefix, base, last, dot, value, revs}} ->
        receipt(scope, %History{region: {base, []}}, dot, value, revs, :sparse, {last, []})

      %{^key => {:receive, source, rev, o}} ->
        received(s, source, elem(key, 1), rev, o)

      %{^key => entry} ->
        lookup_entry(s, scope, key, entry, Map.get(s.heads, scope))

      _ ->
        :error
    end
  end

  defp received(s, {:ownership, caller, _} = source, caller, rev, o) do
    case s.requests do
      %{^source => {{:receive, _, snapshot}, %Outcome{}}} ->
        if supplier?(s, caller, snapshot, source),
          do: {:ok, {{:receive, rev, snapshot}, o}},
          else: {:error, :indeterminate}

      _ ->
        {:error, :indeterminate}
    end
  end

  defp received(_, _, _, _, _), do: {:error, :indeterminate}

  # Never consult the receipt or checkpoints being validated during restore.
  def restore_input(s, entry), do: restore(Inputs.view(s), input(entry), [], [], %{})

  defp lookup_entry(s, _, key, entry, {key, fp, outcome, _, _, _}) do
    with :ok <- linked(Inputs.view(s), input(entry)), do: {:ok, {fp, outcome}}
  end

  defp lookup_entry(s, scope, key, entry, head) do
    requests = Inputs.view(s)
    prefix = if head, do: Map.get(s.checkpoints, scope, %{}), else: %{}

    with {:ok, h} <- context(requests, key, entry, head, prefix) do
      unpack(scope, entry, h)
    end
  end

  defp context(requests, _, {:exact, {:value, key}, _, _, _}, _, _),
    do: Inputs.fetch(requests, key)

  defp context(_, _, {:blind, _, _, _, _}, _, _), do: {:ok, %History{}}

  defp context(requests, _, {_, {:joined, _, source}, _, _, _}, _, prefix),
    do: restore(requests, source, [], [], prefix)

  # On an exact chain we can walk backwards from the complete head
  # by removing only actual additions. Stop at any independent base or
  # sparse addition. Bound the search even on an unrelated lookup.
  defp context(
         requests,
         key,
         {:exact, parent, dot, _, _},
         {head, _, outcome, joined, _, _},
         prefix
       )
       when not is_struct(parent, History) do
    case prefix do
      %{^parent => h} when h != :cold ->
        with :ok <- linked(requests, parent), do: {:ok, h}

      %{^key => h} when h != :cold ->
        prior_exact(requests, parent, h, [dot])

      _ ->
        case recent(requests, head, key, [], 16) do
          nil -> restore(requests, parent, [], [], prefix)
          dots -> prior_exact(requests, parent, joined || outcome.effect.history, [dot | dots])
        end
    end
  end

  defp context(requests, _, entry, _, prefix),
    do: restore(requests, input(entry), [], [], prefix)

  defp recent(_, key, key, dots, _), do: dots
  defp recent(_, _, _, _, 0), do: nil

  defp recent(requests, head, key, dots, n) do
    case requests do
      %{^head => {kind, parent, dot, _, _}} when kind in [:exact, :blind] ->
        recent(requests, parent, key, [dot | dots], n - 1)

      %{^head => {:clear, parent}} ->
        recent(requests, parent, key, dots, n - 1)

      _ ->
        nil
    end
  end

  defp prior_exact(requests, parent, h, dots) do
    with :ok <- linked(requests, parent) do
      {:ok, Enum.reduce(dots, h, &History.drop_dot(&2, &1))}
    end
  end

  # A cached prefix saves materialization only. Still check all links.
  defp linked(requests, key), do: linked(requests, key, map_size(requests))

  defp linked(requests, {:value, key}, _) do
    with {:ok, _} <- Inputs.fetch(requests, key), do: :ok
  end

  defp linked(requests, {:base, key}, _) do
    case requests do
      %{^key => entry} when is_struct(elem(entry, 1), History) -> :ok
      _ -> {:error, :indeterminate}
    end
  end

  defp linked(requests, {:joined, key, _}, left), do: linked(requests, key, left)
  defp linked(_, :empty, _), do: :ok
  defp linked(_, %History{}, _), do: :ok
  defp linked(_, _, 0), do: {:error, :indeterminate}

  defp linked(requests, key, left) do
    case requests do
      %{^key => {_, %Outcome{effect: %DITCSet{}}}} ->
        :ok

      %{^key => entry} when elem(entry, 0) in [:blind, :exact, :sparse, :clear] ->
        linked(requests, elem(entry, 1), left - 1)

      _ ->
        {:error, :indeterminate}
    end
  end

  def unpack(scope, {:clear, _}, h) do
    token = %Token{scope: scope, history: h}
    {:ok, delta} = DITCSet.prepare_clear(%DITCSet{scope: scope}, token)
    {:ok, {{:clear, token}, %Outcome{effect: delta, revisions: []}}}
  end

  def unpack(scope, {:sparse, _, dot, v, revs, region}, h),
    do: receipt(scope, h, dot, v, revs, :sparse, region)

  def unpack(scope, {_, _, dot, v, revs}, h), do: receipt(scope, h, dot, v, revs, :exact, nil)

  defp receipt({n, _, _} = scope, h, {<<>>, x, height}, v, rev, mode, region)
       when is_integer(rev),
       do: receipt(scope, h, {n, x, height}, v, [{n, rev}], mode, region)

  defp receipt(scope, h, dot, v, revs, mode, region) do
    token = %Token{scope: scope, history: h}

    next =
      if mode == :exact,
        do: History.add_dot(h, dot),
        else: %{h | region: Region.extend(h.region, region)}

    delta = DITCSet.record(scope, next, %{dot => v})
    {:ok, {{:put, token, v, mode}, %Outcome{effect: delta, revisions: revs}}}
  end

  defp restore(requests, {:value, key}, dots, regions, prefix) do
    with {:ok, h} <- Inputs.fetch(requests, key), do: restore(requests, h, dots, regions, prefix)
  end

  defp restore(requests, {:base, key}, dots, regions, prefix) do
    case requests do
      %{^key => entry} when is_struct(elem(entry, 1), History) ->
        restore(requests, elem(entry, 1), dots, regions, prefix)

      _ ->
        {:error, :indeterminate}
    end
  end

  defp restore(requests, :empty, dots, regions, prefix),
    do: restore(requests, %History{}, dots, regions, prefix)

  defp restore(requests, {:joined, key, _}, dots, regions, prefix),
    do: restore(requests, key, dots, regions, prefix)

  defp restore(_, %History{} = base, [], [], _), do: {:ok, base}

  defp restore(_, %History{} = base, dots, regions, _) do
    cloud = MapSet.union(base.cloud, MapSet.new(dots))
    {positions, regions} = added_points(regions, base.positions, [])

    {:ok,
     %{
       base
       | cloud: cloud,
         positions: positions,
         region: Enum.reduce(regions, base.region, &Region.extend(&2, &1))
     }}
  end

  defp restore(requests, key, dots, regions, prefix) when is_map(prefix),
    do: restore(requests, key, dots, regions, {prefix, map_size(requests)})

  defp restore(_, _, _, _, {_, 0}), do: {:error, :indeterminate}

  defp restore(requests, key, dots, regions, {prefix, left}) do
    case prefix do
      %{^key => history} when history != :cold ->
        with :ok <- linked(requests, key), do: restore(requests, history, dots, regions, prefix)

      _ ->
        step(requests, key, dots, regions, {prefix, left - 1})
    end
  end

  defp added_points([], acc, regions), do: {acc, Enum.reverse(regions)}

  defp added_points([{n, _, _} = d | tail], acc, regions) when is_binary(n),
    do: added_points(tail, DITCSet.Positions.put(acc, d), regions)

  defp added_points([region | tail], acc, regions),
    do: added_points(tail, acc, [region | regions])

  defp step(requests, key, dots, regions, prefix) do
    case requests do
      %{^key => {kind, parent, dot, _, _}} when kind in [:exact, :blind] ->
        regions = if elem(dot, 1) == <<>>, do: regions, else: [dot | regions]
        restore(requests, parent, [dot | dots], regions, prefix)

      %{^key => {:sparse, parent, _, _, _, region}} ->
        restore(requests, parent, dots, [region | regions], prefix)

      %{^key => {:clear, parent}} ->
        restore(requests, parent, dots, regions, prefix)

      %{^key => {_, %Outcome{effect: %DITCSet{history: base}}}} ->
        restore(requests, base, dots, regions, prefix)

      _ ->
        {:error, :indeterminate}
    end
  end
end
