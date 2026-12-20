defmodule DITCSet.Authority do
  @moduledoc false
  alias DITCSet.{Clock, History}
  alias DITCSet.Commit.Outcome

  # With one unpartitioned root and only PUT/clear rows, every step
  # has a distinct scalar height h, generation h, and the seed holder.
  # Check the whole interval by range and uniqueness, in any map order.
  def validate(%{owners: owners, namespace: n, founder: who} = s, groups)
      when map_size(owners) == 1 and map_size(groups) == 0 and is_binary(who) do
    case Map.to_list(owners) do
      [{{^n, rev}, {^who, %Clock{id: 1, namespace: ^n, tree: g}, g}}]
      when is_integer(g) and g >= 0 ->
        if rev === DITCSet.Ownership.number(g, 1) and root_steps?(s.requests, n, who, g),
          do: {:ok, s},
          else: replay(s, groups)

      _ ->
        replay(s, groups)
    end
  end

  def validate(s, groups), do: replay(s, groups)

  defp root_steps?(requests, n, who, g) do
    local = if byte_size(n) > 64, do: <<>>, else: n

    steps =
      :maps.fold(
        fn
          {:ownership, _, _}, _, _ ->
            throw(:general)

          _, {:clear, _}, seen ->
            seen

          key, {kind, _, {^local, <<>>, h}, _, refs}, seen
          when kind in [:exact, :blind] and is_integer(h) and h > 0 and h <= g ->
            rev = DITCSet.Ownership.number(h, 1)
            expected = if byte_size(n) > 64, do: rev, else: [{n, rev}]

            if refs !== expected or caller(key) !== who or is_map_key(seen, h),
              do: throw(:general)

            Map.put(seen, h, true)

          _, _, _ ->
            throw(:general)
        end,
        %{},
        requests
      )

    map_size(steps) == g
  catch
    :general -> false
  end

  # Reconstruct the active cut from the seed. Lifecycle commands name
  # their inputs. PUT fingerprints intentionally omit the revision, but
  # PUT preserves the entire ID and advances exactly one generation.
  # The resulting revision uniquely identifies that edge.
  defp replay(s, groups) do
    edges = :maps.fold(&index(&1, &2, &3, s), %{}, s.requests)
    {:ok, root} = Clock.seed(s.namespace)
    holder = Map.get_lazy(s, :founder, fn -> initial_holder(s, edges) end)
    true = is_binary(holder)
    initial = {s, groups, edges, %{}, map_size(s.owners), map_size(edges)}
    {verified, _, _, pending, 0, 0} = walk({s.namespace, 0}, holder, root, 0, nil, initial)
    true = map_size(pending) == 0
    {:ok, Map.put(verified, :founder, holder)}
  end

  # Earlier images did not persist the seed holder separately.
  defp initial_holder(%{namespace: n} = s, edges) do
    case edges do
      %{{^n, 0} => {who, _, _, _}} -> who
      %{{:put, {^n, 1}} => {who, _}} -> who
      _ -> elem(Map.fetch!(s.owners, {n, 0}), 0)
    end
  end

  defp index({:ownership, who, _} = key, {:receive, source, rev, o}, edges, s) do
    {{:receive, _, snap}, %Outcome{}} = Map.fetch!(s.requests, source)
    insert(edges, rev, {who, key, {:receive, rev, snap}, o})
  end

  defp index({:ownership, who, _} = key, {cmd, %Outcome{} = o}, edges, _) do
    row = {who, key, cmd, o}
    edges = insert(edges, elem(cmd, 1), row)

    case cmd do
      {:join, _, r} -> insert(edges, r, row)
      _ -> edges
    end
  end

  defp index(_, {:clear, _}, edges, _), do: edges

  # Legacy full receipts may describe an imported record at revision
  # zero. The seed is never the successor of a local issuance.
  defp index(
         key,
         {{:put, %{scope: scope, history: h}, value, _},
          %Outcome{effect: %DITCSet{scope: scope, history: h, live: live}, revisions: [{n, 0}]}},
         edges,
         %{namespace: n}
       ) do
    [{{^n, _, _} = dot, ^value}] = Map.to_list(live)
    true = DITCSet.Requests.scoped?(key, scope) and History.contains?(h, dot)
    edges
  end

  defp index(
         key,
         {{:put, _, value, _}, %Outcome{effect: %DITCSet{} = delta, revisions: refs}},
         edges,
         s
       ) do
    [{dot, ^value}] = Map.to_list(delta.live)
    write(edges, key, History.key(dot), refs, s.namespace)
  end

  defp index(_, {{:clear, _}, %Outcome{effect: %DITCSet{}, revisions: []}}, edges, _), do: edges

  defp index(key, {:prefix, _, _, dot, _, refs}, edges, s),
    do: write(edges, key, dot, refs, s.namespace)

  defp index(key, row, edges, s) when elem(row, 0) in [:exact, :blind, :sparse],
    do: write(edges, key, elem(row, 2), elem(row, 4), s.namespace)

  defp write(edges, key, dot, refs, n) do
    rev =
      case refs do
        [{^n, _} = rev] -> rev
        x when is_integer(x) and byte_size(n) > 64 -> {n, x}
      end

    insert(edges, {:put, rev}, {caller(key), dot})
  end

  defp caller({_, who, _}), do: who

  defp caller(
         <<a, _::binary-size(a), b, _::binary-size(b), c, _::binary-size(c), d,
           who::binary-size(d), _::binary>>
       ),
       do: who

  defp insert(edges, rev, row) do
    if Map.has_key?(edges, rev), do: throw(:invalid)
    Map.put(edges, rev, row)
  end

  # Every generated revision is unique by disjointness and increasing
  # generation. Count consumed edges instead of copying the map on delete.
  defp walk(rev, who, w, g, group, {_, _, edges, _, _, left} = acc) do
    case edges do
      %{^rev => {^who, key, cmd, o}} ->
        transition(cmd, o, {rev, who, w, g, group, key}, put_elem(acc, 5, left - 1))

      _ ->
        next = Clock.revision(w, g + 1)

        case Map.get(edges, {:put, next}) do
          {^who, dot} ->
            {:ok, writer, issued, _} = Clock.issue(w, :exact)
            ^dot = History.key(issued)
            walk(next, who, writer, g + 1, nil, put_elem(acc, 5, left - 1))

          _ ->
            active(rev, who, w, g, group, acc)
        end
    end
  end

  defp active(rev, who, w, g, group, {s, _, _, _, count, _} = acc) do
    next =
      case Map.fetch!(s.owners, rev) do
        {^who, ^w, ^g} ->
          acc

        {^who, stored, ^g} ->
          :ok = Clock.check_legacy_tree(w, stored)
          put_elem(acc, 0, %{s | owners: %{s.owners | rev => {who, w, g}}})
      end

    case Map.fetch(s.shares, rev) do
      :error -> :ok
      {:ok, {^group, _}} -> :ok
      _ -> throw(:invalid)
    end

    put_elem(next, 4, count - 1)
  end

  defp transition(
         {:fork, rev, other},
         %Outcome{effect: :ownership, revisions: [l, r]},
         {rev, who, w, g, group, key},
         {_, groups, _, _, _, _} = acc
       )
       when is_binary(other) do
    {:ok, left, right} = Clock.fork(w)
    # Verify a potentially large shared value only once, at its source.
    {left, right, group} =
      case groups do
        %{^key => {tree, _}} ->
          {Clock.share(left, tree), Clock.share(right, tree), key}

        _ ->
          {left, right, group}
      end

    rest = follow(l, who, left, g + 1, group, acc)
    follow(r, other, right, g + 1, group, rest)
  end

  defp transition(
         {:transfer, rev, other},
         %Outcome{effect: :ownership, revisions: [next]},
         {rev, _, w, g, group, _},
         acc
       )
       when is_binary(other),
       do: follow(next, other, w, g + 1, group, acc)

  defp transition(
         {:receive, rev, snap},
         %Outcome{effect: :ownership, revisions: [next]},
         {rev, who, w, g, group, _},
         acc
       ) do
    {:ok, observed} = Clock.observe(w, snap)
    follow(next, who, observed, g + 1, if(observed === w, do: group), acc)
  end

  defp transition(
         {:void, rev},
         %Outcome{effect: {:void, dot}, revisions: [next]},
         {rev, who, w, g, _, _},
         acc
       ) do
    {:ok, writer, ^dot, _} = Clock.issue(w, :exact)
    follow(next, who, writer, g + 1, nil, acc)
  end

  defp transition(
         {:join, _, _},
         %Outcome{effect: :ownership, revisions: [next]},
         {_, who, w, g, _, key},
         {_, _, _, waiting, _, _} = acc
       ) do
    case Map.pop(waiting, key) do
      {nil, _} ->
        put_elem(acc, 3, Map.put(waiting, key, {w, g}))

      {{other, generation}, pending} ->
        {:ok, joined} = Clock.join(w, other)
        follow(next, who, joined, max(g, generation) + 1, nil, put_elem(acc, 3, pending))
    end
  end

  defp follow(rev, who, w, generation, group, acc) do
    ^rev = Clock.revision(w, generation)
    walk(rev, who, w, generation, group, acc)
  end
end
