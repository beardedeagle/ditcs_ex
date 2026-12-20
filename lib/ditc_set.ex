defmodule DITCSet do
  @moduledoc """
  Pure multi-value records scoped by binary namespace, key and incarnation.
  Use only trusted local values or authenticated, purpose-bound decoded packets.
  A successful pure write is tentative until conditionally committed. See
  `DITCSet.Clock` for allocation and the README for recovery.
  """
  alias DITCSet.{Blocks, Clock, History, Positions, Region}

  @type scope :: {binary(), binary(), binary()}
  @type bindings :: %{optional(Clock.dot()) => binary()}
  @type error ::
          Clock.error() | {:error, :scope | :invalid_input | :binding_conflict | :not_fresh}
  @type mode :: :exact | :sparse
  @enforce_keys [:scope]
  defguardp indexed(n, live) when n <= 1 or n * 5 <= map_size(live) * 3
  @compile {:inline, removals: 1, merge_removals: 5, survivors: 3}
  defstruct [:scope, positions: %{}, live: %{}, history: %History{}, removed: []]

  @opaque t :: %__MODULE__{
            scope: scope(),
            live: bindings(),
            positions:
              Positions.t() | %{optional(pos_integer()) => term(), origin_mass: non_neg_integer()},
            history: History.t(),
            removed: [Clock.dot()] | MapSet.t(Clock.dot()) | {:minimum, pos_integer()} | nil
          }

  defmodule Token do
    @moduledoc "Complete read context for one scope. A token grants no writer rights."
    @enforce_keys [:scope, :history]
    defstruct @enforce_keys
    @type t :: DITCSet.token()
  end

  @opaque token :: %Token{scope: scope(), history: History.t()}

  @doc "Return the namespace, key and incarnation of a record or read token."
  @spec scope(t() | token()) :: scope() | error()
  def scope(%kind{scope: scope}) when kind in [__MODULE__, Token], do: scope
  def scope(_), do: {:error, :invalid_input}

  @doc "Start empty. Use a fresh incarnation when reusing a key."
  @spec new(binary(), binary(), binary()) :: {:ok, t()} | error()
  def new(n, k, i) when is_binary(n) and is_binary(k) and is_binary(i),
    do: {:ok, %__MODULE__{scope: {n, k, i}}}

  def new(_, _, _), do: {:error, :scope}

  @doc "Return every live binding and the complete read context."
  @spec get(t()) :: {bindings(), Token.t()} | error()
  def get(%__MODULE__{} = s), do: {s.live, context(s)}
  def get(_), do: {:error, :invalid_input}

  @doc "Extract the record's entire history, including observed removals."
  @spec context(t()) :: Token.t() | error()
  def context(%__MODULE__{} = s), do: %Token{scope: s.scope, history: s.history}
  def context(_), do: {:error, :invalid_input}

  @doc "An empty context authorizes no removals."
  @spec blind(t()) :: Token.t() | error()
  def blind(%__MODULE__{} = s), do: %Token{scope: s.scope, history: %History{}}
  def blind(_), do: {:error, :invalid_input}

  @doc "Combine two authorized reads from the same scope."
  @spec combine(Token.t(), Token.t()) :: {:ok, Token.t()} | error()
  def combine(%Token{scope: k} = a, %Token{scope: k} = b),
    do: {:ok, %{a | history: History.union(a.history, b.history, elem(a.scope, 0))}}

  def combine(%Token{}, %Token{}), do: {:error, :scope}
  def combine(_, _), do: {:error, :invalid_input}

  @doc "Test a genuine write witness of this scope, whether live or removed."
  @spec contains?(t() | Token.t(), Clock.dot()) :: boolean()
  def contains?(%kind{scope: {n, _, _}, history: history}, {n, x, h} = dot)
      when kind in [__MODULE__, Token] and is_bitstring(x) and is_integer(h) and h > 0,
      do: DITCSet.Tree.point?(x) and History.contains?(history, dot)

  def contains?(_, _), do: false

  @doc """
  Allocate one write, superseding only the verified client context.
  Return the successor writer, local record and self-contained write delta.
  Use `:exact` for a bare new dot or `:sparse` to compact its actual footprint.
  Existing evidence survives either choice. The freshness check catches local reuse only. Fence all writers at commit.
  """
  @spec put(Clock.t(), t(), Token.t(), binary(), mode()) :: {:ok, Clock.t(), t(), t()} | error()
  def put(writer, record, token, payload, mode \\ :exact)

  def put(writer, record, token, value, mode) do
    with {:ok, next, delta, region} <- prepare_write(writer, record, token, value, mode),
         {:ok, result} <- apply_new(record, token, delta, region) do
      {:ok, next, result, delta}
    end
  end

  # With a complete current read the new delta already is the result.
  defp apply_write(%{history: h}, %{history: h}, delta), do: {:ok, delta}
  defp apply_write(record, _, delta), do: sync(record, delta)

  # A concurrent materialization can already account for the selected
  # dot. Preserve conflict detection and observed removal in that case.
  @doc false
  @spec merge_write(t(), Token.t(), t(), Region.t() | nil) :: {:ok, t()} | error()
  def merge_write(%{history: h}, %{history: h}, delta, _), do: {:ok, delta}

  def merge_write(current, token, delta, region) do
    [d] = Map.keys(delta.live)

    if contains?(current, d),
      do: sync(current, delta),
      else: apply_new(current, token, delta, region)
  end

  # Only called for a newly issued write. First apply the client's clear
  # to the current materialization. Its past may be stale or remote.
  @doc false
  def apply_new(%{history: h}, %{history: h}, delta, _), do: {:ok, delta}

  def apply_new(record, token, delta, region) do
    with {:ok, cleared, _} <- discard(record, token) do
      [{dot, v}] = Map.to_list(delta.live)

      history =
        if region do
          %{cleared.history | region: Region.extend(cleared.history.region, region)}
        else
          History.add_dot(cleared.history, dot)
        end

      live = Map.put(cleared.live, dot, v)

      removed =
        case history.region do
          {0, []} -> merge_removals(hint(cleared), [], history, live, record.scope)
          _ -> sparse_minimum(history, live, cleared, dot)
        end

      {:ok,
       %{
         cleared
         | history: history,
           live: live,
           removed: removed,
           positions: add_live(cleared.positions, dot, history, live)
       }}
    end
  end

  defp discard(record, %{history: h}) when h == %History{}, do: {:ok, record, nil}
  # Probe the supplied explicit keys, not every local sibling.
  defp discard(
         %{scope: {n, _, _}, live: live, history: h} = record,
         %{history: %{region: {0, []}, cloud: read}} = token
       )
       when map_size(live) > 32 do
    if MapSet.size(read) <= MapSet.size(h.cloud) and
         excluded?(MapSet.to_list(read), n, h.cloud, live),
       do: {:ok, record, nil},
       else: clear(record, token)
  end

  defp discard(%{removed: {:minimum, low}, history: h} = record, %{history: read} = token) do
    if MapSet.size(read.cloud) == 0 and earlier?(read.region, h.region, low),
      do: {:ok, record, nil},
      else: clear(record, token)
  end

  defp discard(record, token), do: clear(record, token)

  defp excluded?([], _, _, _), do: true

  defp excluded?([key | rest], n, cloud, live) when byte_size(n) <= 64 do
    not is_map_key(live, key) and MapSet.member?(cloud, key) and excluded?(rest, n, cloud, live)
  end

  defp excluded?([{_, x, h} = key | rest], n, cloud, live) do
    MapSet.member?(cloud, key) and not is_map_key(live, {n, x, h}) and
      excluded?(rest, n, cloud, live)
  end

  # The read must be contained spatially, and end strictly below every
  # survivor. Neither the count nor the highest accounted dot proves this.
  defp earlier?({p, []}, {high, []}, low) when is_integer(p) and is_integer(high),
    do: p <= high and p < low

  defp earlier?({{0, []}, r}, {{0, []}, s}, low), do: earlier?(r, s, low)
  defp earlier?({l, {0, []}}, {s, {0, []}}, low), do: earlier?(l, s, low)
  defp earlier?(_, _, _), do: false

  defp prefix?({p, []}) when is_integer(p), do: p > 0
  defp prefix?({{0, []}, r}), do: prefix?(r)
  defp prefix?({l, {0, []}}), do: prefix?(l)
  defp prefix?(_), do: false

  # Exact removal sets and this sparse index have disjoint domains.
  # Rebuild on import. A fresh extension can only lower the minimum.
  defp sparse_minimum(_, live, _, _) when map_size(live) <= 32, do: nil

  defp sparse_minimum(h, live, prev, {_, _, height}) do
    if MapSet.size(h.cloud) == 0 and prefix?(h.region) do
      case prev.removed do
        {:minimum, low} -> {:minimum, min(low, height)}
        _ -> {:minimum, minimum(Map.keys(live), height)}
      end
    end
  end

  defp minimum([], low), do: low
  defp minimum([{_, _, h} | rest], low), do: minimum(rest, min(h, low))

  defp lower(%{removed: {:minimum, low}}, _), do: low
  # An unindexed large fragment can start anywhere. One is a safe
  # lower bound. Verify it against the survivors before using it.
  defp lower(_, live) when map_size(live) > 32, do: 1
  defp lower(_, live), do: minimum(Map.keys(live), nil)

  defp merged_removals(x, y, %{region: {0, []}} = h, live, a, _, _, _),
    do: merge_removals(x, y, h, live, a.scope)

  defp merged_removals(_, _, h, live, a, b, {left, right}, index) do
    if map_size(live) > 32 and MapSet.size(h.cloud) == 0 and prefix?(h.region) do
      low = min(lower(a, left), lower(b, right))

      # A consecutive batch can move the first survivor by one height per
      # deletion. Never spend more probes on a gap than a scan would take.
      dropped = map_size(a.live) - map_size(left) + (map_size(b.live) - map_size(right))
      budget = min(map_size(live), max(32, dropped + 1))
      {:minimum, next_live(live, index, elem(a.scope, 0), low, budget)}
    end
  end

  # Filtering cannot lower the minimum. Check nearby heights against
  # both the origin and the non-origin index. Never enumerate a jump.
  defp next_live(live, _, _, _, 0), do: minimum(Map.keys(live), nil)

  defp next_live(live, index, n, h, _)
       when is_map_key(live, {n, <<>>, h}) or is_map_key(index, h), do: h

  defp next_live(live, index, n, h, left), do: next_live(live, index, n, h + 1, left - 1)

  # Keep the origin sum alongside other points so that repeatedly adding
  # and removing the last non-origin point never rescans the live map.
  defp plain(%{origin_mass: _} = index), do: Map.delete(index, :origin_mass)
  defp plain(positions), do: positions

  defp live_index(index, %{region: {0, []}}, _), do: plain(index)
  defp live_index(index, _, live) when map_size(live) <= 32, do: plain(index)
  defp live_index(%{origin_mass: _} = index, _, _), do: index

  defp live_index(index, _, live) do
    Map.put(index, :origin_mass, origin_sum(Map.keys(live), 0))
  end

  defp origin_sum([], sum), do: sum
  defp origin_sum([{_, <<>>, h} | rest], sum), do: origin_sum(rest, sum + h)
  defp origin_sum([_ | rest], sum), do: origin_sum(rest, sum)

  # A height sum is not a spatial point. Removing bindings from two
  # origin-only inputs cannot introduce a non-origin coordinate.
  defp origin_only?(index) do
    map_size(index) == 0 or (map_size(index) == 1 and is_map_key(index, :origin_mass))
  end

  defp origin({_, <<>>, h}), do: h
  defp origin(_), do: 0

  defp add_live(%{origin_mass: _} = index, dot, _, _), do: add_indexed(index, dot)

  defp add_live(index, dot, history, live),
    do: live_index(Positions.put(index, dot), history, live)

  defp add_indexed(%{origin_mass: sum} = index, dot),
    do: Positions.put(%{index | origin_mass: sum + origin(dot)}, dot)

  defp drop_live(%{origin_mass: sum} = index, dot),
    do: Positions.delete(%{index | origin_mass: sum - origin(dot)}, dot)

  defp drop_live(index, dot), do: Positions.delete(index, dot)

  defp add_right(index, _, right, _) when map_size(right) == 0, do: index

  defp add_right(%{origin_mass: _} = index, left, right, _) do
    :maps.fold(
      fn dot, _, acc ->
        if Map.has_key?(left, dot), do: acc, else: add_indexed(acc, dot)
      end,
      index,
      right
    )
  end

  defp add_right(index, _, _, peer) when map_size(peer) == 0, do: index

  defp add_right(index, _, right, _),
    do: Positions.union(index, Positions.new(Map.keys(right)))

  @doc false
  def prepare_put(writer, record, token, value, mode) do
    with {:ok, next, delta, _} <- prepare_write(writer, record, token, value, mode),
         do: {:ok, next, delta}
  end

  @doc false
  def prepare_write(
        writer,
        %__MODULE__{scope: {n, _, _} = k} = s,
        %Token{scope: k} = c,
        value,
        mode
      )
      when is_binary(value) and mode in [:exact, :sparse] do
    with :ok <- Clock.check_writer(writer, n),
         {:ok, next, dot, footprint} <- Clock.issue_write(writer, mode),
         false <-
           History.contains?(s.history, dot, :issued) or
             History.contains?(c.history, dot, :issued) do
      {history, region} = History.issue(c.history, dot, footprint, mode)
      live = %{dot => value}

      delta = %__MODULE__{
        scope: k,
        history: history,
        live: live,
        positions: Positions.put(%{}, dot),
        removed: difference(history, live, k)
      }

      {:ok, next, delta, region}
    else
      true -> {:error, :not_fresh}
      {:error, _} = error -> error
    end
  end

  def prepare_write(_, %__MODULE__{scope: k}, %Token{scope: j}, _, _) when k != j,
    do: {:error, :scope}

  def prepare_write(_, _, _, _, _), do: {:error, :invalid_input}

  @doc "Remove only observed writes. Return the local record and replayable clear delta."
  @spec clear(t(), Token.t()) :: {:ok, t(), t()} | error()
  def clear(s, c) do
    with {:ok, delta} <- prepare_clear(s, c),
         {:ok, result} <- apply_write(s, c, delta),
         do: {:ok, result, delta}
  end

  @doc false
  def prepare_clear(%__MODULE__{scope: k}, %Token{scope: k} = c),
    do: {:ok, record(k, c.history, %{})}

  def prepare_clear(%__MODULE__{}, %Token{}), do: {:error, :scope}
  def prepare_clear(_, _), do: {:error, :invalid_input}

  @doc "Reconcile complete records or replay a committed delta. Reject conflicting live bindings."
  @spec sync(t(), t()) :: {:ok, t()} | error()
  def sync(%__MODULE__{scope: k} = a, %__MODULE__{scope: k} = b) do
    cond do
      empty?(a) ->
        {:ok, b}

      empty?(b) ->
        {:ok, a}

      a === b ->
        {:ok, a}

      plain_pair?(a, b) ->
        filter_both(a, b)

      asymmetric?(a, b) ->
        small(a, b)

      asymmetric?(b, a) ->
        small(b, a)

      true ->
        reconcile(a, b)
    end
  end

  def sync(%__MODULE__{}, %__MODULE__{}), do: {:error, :scope}
  def sync(_, _), do: {:error, :invalid_input}

  defp asymmetric?(a, b), do: map_size(a.live) > 32 and 2 * map_size(b.live) < map_size(a.live)

  defp plain_pair?(%{history: %{region: {0, []}}, removed: []}, %{
         history: %{region: {0, []}},
         removed: []
       }),
       do: true

  defp plain_pair?(_, _), do: false

  defp empty?(%{live: live, history: %{region: {0, []}, cloud: cloud}}) when map_size(live) == 0,
    do: MapSet.size(cloud) == 0

  defp empty?(_), do: false

  # Restrict the large side to actual candidate bindings. A one-height
  # removal can contain multiple points, even if the sender has no values.
  defp small(a, %{history: h} = b) do
    cond do
      2 * MapSet.size(h.cloud) > map_size(a.live) ->
        reconcile(a, b)

      h.region == {0, []} ->
        narrow(a, b, History.dots(h.cloud, a.scope))

      height = Region.single_height(h.region) ->
        candidates = Positions.candidates(a.positions, elem(a.scope, 0), height, h.region)
        narrow(a, b, History.dots(h.cloud, a.scope) ++ candidates)

      true ->
        budget = div(map_size(a.live), 4)

        case Positions.bounded(a.positions, elem(a.scope, 0), h.region, budget) do
          :broad -> reconcile(a, b)
          dots -> narrow(a, b, History.dots(h.cloud, a.scope) ++ dots)
        end
    end
  end

  defp narrow(a, b, dots) do
    {left, positions} =
      Enum.reduce(dots, {a.live, a.positions}, fn dot, {live, index} = acc ->
        if Map.has_key?(live, dot) and not Map.has_key?(b.live, dot) and
             History.contains?(b.history, dot) do
          {Map.delete(live, dot), drop_live(index, dot)}
        else
          acc
        end
      end)

    right = filter(b, a)

    positions = add_right(positions, left, right, b.positions)

    if a.history.region == {0, []} and b.history.region == {0, []} do
      removed = narrow_hint(b, dots)
      finish(a, b, left, right, hint(a), removed, positions)
    else
      finish(a, b, left, right, nil, nil, positions)
    end
  end

  # For an exact packet dots is the complete cloud. After survivor
  # selection an empty live map makes every one of those dots a removal.
  defp narrow_hint(%{history: %{cloud: cloud}, live: live}, dots) when map_size(live) == 0 do
    if MapSet.size(cloud) <= 32, do: Enum.sort(dots), else: cloud
  end

  defp narrow_hint(%{history: %{cloud: cloud}, live: live} = b, dots) do
    removals(b) ||
      if MapSet.size(cloud) - map_size(live) <= 32 do
        dots |> Enum.reject(&Map.has_key?(live, &1)) |> Enum.sort()
      else
        Enum.reduce(Map.keys(live), cloud, &MapSet.delete(&2, History.key(&1)))
      end
  end

  # Two clears have no survivor or conflict candidates. Their complete
  # histories still have to be combined, including any explicit dots.
  defp reconcile(%{live: x} = a, %{live: y} = b)
       when map_size(x) == 0 and map_size(y) == 0 do
    history = History.union(a.history, b.history, elem(a.scope, 0))
    {:ok, record(a.scope, history, %{})}
  end

  # With identical histories every one-sided binding is removed.
  # Intersect the live domains, still checking common values for conflicts.
  defp reconcile(%{history: h} = a, %{history: h} = b) do
    live = :maps.intersect(a.live, b.live)

    if compatible?(live, a.live),
      do: {:ok, record(a.scope, h, live)},
      else: {:error, :binding_conflict}
  end

  defp reconcile(%{history: %{region: {0, []}}} = a, %{history: %{region: {0, []}}} = b),
    do: filter_both(a, b)

  defp reconcile(%{history: %{region: {0, []}}} = a, b), do: mixed(a, b)
  defp reconcile(a, %{history: %{region: {0, []}}} = b), do: mixed(b, a)

  # When the region is shared, a live dot outside the other history
  # must be in its own cloud and absent from the other cloud.
  defp reconcile(%{history: %{region: r}} = a, %{history: %{region: r}} = b) when r != {0, []} do
    left = shared_survivors(a, b)
    right = shared_survivors(b, a)
    finish(a, b, left, right, nil, nil)
  end

  # Each live dot is covered by its own history. For two cloud-free leaves
  # only the prefix and the tail starting at the first overlap can be shared.
  defp reconcile(
         %{history: %{region: {m, _} = x, cloud: c}} = a,
         %{history: %{region: {n, _} = y, cloud: d}} = b
       )
       when is_integer(m) and is_integer(n) do
    if MapSet.size(c) == 0 and MapSet.size(d) == 0 and
         Region.run_count(x) + Region.run_count(y) <= 2 * (map_size(a.live) + map_size(b.live)) do
      prefix = min(m, n)
      tail = Region.first_overlap(x, y)
      {left, dropped} = prefix_survivors(a.live, b, prefix, tail)
      {right, removed} = prefix_survivors(b.live, a, prefix, tail)

      case {a.positions, b.positions} do
        {%{origin_mass: first}, %{origin_mass: second}}
        when map_size(a.positions) == 1 and map_size(b.positions) == 1 ->
          sums = {:origins, first + second, dropped, removed}
          finish(a, b, left, right, nil, nil, sums)

        _ ->
          finish(a, b, left, right, nil, nil)
      end
    else
      mixed_leaves(a, b, x, y)
    end
  end

  defp reconcile(a, b), do: filter_both(a, b)

  # A split can leave the old directory intact under a new root. Otherwise
  # verify that only the last run changed or new runs followed its endpoint.
  defp mixed_leaves(a, b, {base, x}, {base, y})
       when is_map(x) and is_map(y) and abs(x.n - y.n) <= 32 do
    cond do
      x == y.left or Blocks.extends?(x, y) -> extended(a, b, x.last)
      y == x.left or Blocks.extends?(y, x) -> extended(b, a, y.last)
      true -> filter_both(a, b)
    end
  end

  defp mixed_leaves(a, b, _, _), do: filter_both(a, b)

  # Both regions agree through high, gaps included. Only explicit dots
  # outside the longer history need adding. Keep large edits on the bulk path.
  defp extended(a, b, high) do
    dots = MapSet.difference(a.history.cloud, b.history.cloud)

    if MapSet.size(dots) > 32 do
      filter_both(a, b)
    else
      extra =
        dots
        |> History.dots(a.scope)
        |> Enum.reject(fn {_, _, h} -> h > high and Region.member?(b.history.region, h) end)

      common = :maps.intersect(b.live, a.live)

      if compatible?(common, b.live) do
        history = Enum.reduce(extra, b.history, &History.add_dot(&2, &1))
        live = Map.merge(common, :maps.with(extra, a.live))
        {:ok, record(a.scope, history, add_unseen(live, a, b, high))}
      else
        {:error, :binding_conflict}
      end
    end
  end

  # A one-sided binding from the longer leaf must be in its cloud or
  # above the shorter region. Either can still be in the shorter cloud.
  defp add_unseen(live, a, b, high) do
    unseen =
      Enum.filter(Map.keys(b.live), fn {_, _, h} = dot ->
        key = History.key(dot)

        (h > high or MapSet.member?(b.history.cloud, key)) and
          not MapSet.member?(a.history.cloud, key)
      end)

    Map.merge(live, :maps.with(unseen, b.live))
  end

  defp shared_survivors(a, b) do
    split = split(Map.keys(a.live), {a.history.cloud, b.history.cloud}, b.live, [], [])
    select(a.live, split)
  end

  defp prefix_survivors(live, _, 0, nil), do: {live, []}

  defp prefix_survivors(live, other, prefix, tail) do
    probe = if tail, do: {prefix, tail, other.history}, else: prefix
    {_, gone} = split = split(Map.keys(live), probe, other.live, [], [])
    {select(live, split), gone}
  end

  # A disjoint exact cloud and a bare region require just one scan.
  # No live conflict or observed removal can cross that partition.
  defp mixed(exact, sparse) do
    if MapSet.size(sparse.history.cloud) == 0 and
         separate?(exact, sparse.history.region) do
      history = %{exact.history | region: sparse.history.region}
      positions = Positions.union(exact.positions, plain(sparse.positions))
      live = Map.merge(exact.live, sparse.live)

      {:ok,
       %{
         exact
         | history: history,
           live: live,
           positions: live_index(positions, history, live),
           removed: nil
       }}
    else
      filter_both(exact, sparse)
    end
  end

  # In a single cell, isolated heights can probe the primary set
  # directly when every explicit point is zero. A range always falls
  # back to querying real dots. Never enumerate its covered heights.
  defp separate?(%{scope: {n, _, _}, history: %{positions: p, cloud: c} = h}, {base, t} = r)
       when map_size(p) == 0 and is_integer(base) and base <= 1 and not is_list(t) do
    {ns, _, _} = first = History.key({n, <<>>, 1})

    cond do
      MapSet.size(c) <= 32 or Region.run_count(r) > 2 * MapSet.size(c) ->
        disjoint_cloud?(h, r)

      base == 1 and MapSet.member?(c, first) ->
        false

      true ->
        isolated_cloud?(h, r, ns)
    end
  end

  defp separate?(exact, r), do: disjoint_cloud?(exact.history, r)

  defp isolated_cloud?(h, {_, t} = r, ns) do
    case isolated(Blocks.chunks(t, []), ns, h.cloud) do
      :range -> disjoint_cloud?(h, r)
      result -> result
    end
  end

  defp isolated([], _, _), do: true
  defp isolated([t | rest], n, c), do: isolated(t, tuple_size(t), rest, n, c)
  defp isolated(_, 0, rest, n, c), do: isolated(rest, n, c)

  defp isolated(t, i, rest, n, c) do
    h = elem(t, i - 1)

    cond do
      is_tuple(h) -> :range
      MapSet.member?(c, {n, <<>>, h}) -> false
      true -> isolated(t, i - 1, rest, n, c)
    end
  end

  defp disjoint_cloud?(%{cloud: cloud}, {base, _} = region) when is_integer(base),
    do: disjoint?(MapSet.to_list(cloud), region)

  defp disjoint_cloud?(%{cloud: cloud}, region) do
    not Enum.any?(History.batch(MapSet.to_list(cloud), region), &elem(&1, 1))
  end

  defp disjoint?([], _), do: true

  defp disjoint?([{_, x, h} | rest], region),
    do: not Region.contains?(region, x, h, :any) and disjoint?(rest, region)

  defp filter_both(a, b) do
    removed_a = removals(a)
    removed_b = removals(b)
    left = survivors(a, b, removed_b)
    right = survivors(b, a, removed_a)
    finish(a, b, left, right, carry(a, removed_a), carry(b, removed_b))
  end

  # Dense differences were not used for selection. Their union is
  # still a useful hint, subject to the same checks on its next use.
  defp carry(%{history: %{region: {0, []}, cloud: cloud}, live: live}, nil)
       when map_size(live) == 0, do: cloud

  defp carry(%{removed: %MapSet{} = set, history: %{region: {0, []}}}, nil), do: set
  defp carry(_, checked), do: checked

  defp finish(a, b, left, right, removed_a, removed_b) do
    positions =
      cond do
        origin_only?(a.positions) and origin_only?(b.positions) ->
          %{}

        map_size(left) == map_size(a.live) and map_size(right) == map_size(b.live) ->
          Positions.union(plain(a.positions), plain(b.positions))

        true ->
          nil
      end

    finish(a, b, left, right, removed_a, removed_b, positions)
  end

  defp finish(a, b, left, right, removed_a, removed_b, positions) do
    live = Map.merge(left, right)

    # Only a common live dot can conflict. A full-size union proves
    # disjointness without a second pass through both sets of keys.
    disjoint = map_size(live) == map_size(left) + map_size(right)

    if disjoint or compatible?(left, right) do
      positions = merged_index(positions, disjoint, live)
      history = History.union(a.history, b.history, elem(a.scope, 0))

      removed =
        merged_removals(removed_a, removed_b, history, live, a, b, {left, right}, positions)

      {:ok,
       %{
         a
         | live: live,
           history: history,
           removed: removed,
           positions: live_index(positions, history, live)
       }}
    else
      {:error, :binding_conflict}
    end
  end

  # The two sums count common live keys twice. Only disjoint survivors
  # allow subtracting the removed heights without revisiting the union.
  defp merged_index({:origins, sum, left, right}, true, _) do
    %{origin_mass: sum - origin_sum(left, 0) - origin_sum(right, 0)}
  end

  defp merged_index({:origins, _, _, _}, false, _), do: %{}
  defp merged_index(nil, _, live), do: Positions.from_live(live)
  defp merged_index(index, _, _), do: index

  defp compatible?(x, y) when map_size(x) > map_size(y), do: compatible?(y, x)
  defp compatible?(x, y), do: Enum.all?(x, fn {d, v} -> Map.get(y, d, v) == v end)

  # The retention boundary is absolute. The relative threshold controls
  # use, so oscillating across it never rebuilds a growing difference.
  @doc false
  def record(scope, history, live), do: record(scope, history, live, Positions.from_live(live))
  @doc false
  def record(scope, history, live, positions) do
    %__MODULE__{
      scope: scope,
      history: history,
      live: live,
      positions: live_index(positions, history, live),
      removed: difference(history, live, scope)
    }
  end

  defp difference(%{region: {0, []}, cloud: cloud}, live, scope) do
    case MapSet.size(cloud) - map_size(live) do
      0 ->
        []

      n when n > 32 and map_size(live) > 32 ->
        MapSet.difference(cloud, MapSet.new(Map.keys(live), &History.key/1))

      n when indexed(n, live) ->
        Enum.sort(Enum.reject(History.dots(cloud, scope), &Map.has_key?(live, &1)))

      _ ->
        nil
    end
  end

  defp difference(h, live, _) do
    if map_size(live) > 32 and MapSet.size(h.cloud) == 0 and prefix?(h.region),
      do: {:minimum, minimum(Map.keys(live), nil)}
  end

  # Narrow edits already checked the actual histories. Propagate a
  # large hint without scanning it. Validate before any survivor decision.
  defp hint(
         %{removed: %MapSet{} = dots, history: %{region: {0, []}, cloud: cloud}, live: live} = s
       ) do
    if MapSet.size(cloud) - map_size(live) > 32, do: dots, else: removals(s)
  end

  defp hint(r), do: removals(r)
  defp merge_removals(nil, _, h, live, scope), do: difference(h, live, scope)
  defp merge_removals(_, nil, h, live, scope), do: difference(h, live, scope)
  defp merge_removals([], [], _, _, _), do: []

  defp merge_removals(a, b, h, live, scope) do
    n = MapSet.size(h.cloud) - map_size(live)

    cond do
      n > 32 and map_size(live) > 32 -> MapSet.union(to_set(a), to_set(b))
      indexed(n, live) and is_list(a) and is_list(b) -> :lists.umerge(a, b)
      indexed(n, live) -> difference(h, live, scope)
      true -> nil
    end
  end

  defp to_set(%MapSet{} = s), do: s
  defp to_set(xs), do: MapSet.new(xs, &History.key/1)

  defp removals(%{history: %{region: {0, []}, cloud: cloud} = h, live: live} = s) do
    case MapSet.size(cloud) - map_size(live) do
      0 ->
        []

      n when not indexed(n, live) ->
        nil

      n ->
        dots = Map.get(s, :removed)
        validate(dots, n, h, live, s.scope)
    end
  end

  defp removals(_), do: nil

  defp validate(%MapSet{} = dots, n, h, live, scope) when n > 32 do
    if MapSet.size(dots) == n and valid_keys?(MapSet.to_list(dots), h.cloud, live, elem(scope, 0)),
      do: dots,
      else: difference(h, live, scope)
  end

  defp validate(dots, n, h, live, scope) do
    if n <= 32 and complete?(dots, n, h.cloud, live, elem(scope, 0)),
      do: dots,
      else: difference(h, live, scope)
  end

  defp valid_keys?([], _, _, _), do: true

  defp valid_keys?([{_, x, h} = key | rest], cloud, live, ns) do
    dot = {ns, x, h}

    History.key(dot) == key and MapSet.member?(cloud, key) and not Map.has_key?(live, dot) and
      valid_keys?(rest, cloud, live, ns)
  end

  defp valid_keys?(_, _, _, _), do: false

  defp complete?([], 0, _, _, _), do: true

  defp complete?([{ns, _, _} = d | rest], n, cloud, live, ns) when n > 0 do
    (rest == [] or d < hd(rest)) and MapSet.member?(cloud, History.key(d)) and
      not Map.has_key?(live, d) and complete?(rest, n - 1, cloud, live, ns)
  end

  defp complete?(_, _, _, _, _), do: false

  defp survivors(%{live: live}, _, _) when map_size(live) == 0, do: live
  defp survivors(a, _, []), do: a.live
  defp survivors(a, b, nil), do: filter(a, b)
  defp survivors(a, _, %MapSet{} = removed), do: Map.drop(a.live, History.dots(removed, a.scope))
  defp survivors(a, _, removed), do: Map.drop(a.live, removed)

  # Decide membership once per key. Choose which side to copy only
  # after measuring the actual losses, without restarting the scan.
  defp filter(%{live: live}, %{history: %{region: r} = h, live: other})
       when not is_integer(elem(r, 0)) and map_size(live) > 8 do
    split =
      Enum.reduce(History.batch(Map.keys(live), r), {[], []}, fn {dot, hit}, {kept, gone} ->
        if (hit or MapSet.member?(h.cloud, History.key(dot))) and not Map.has_key?(other, dot),
          do: {kept, [dot | gone]},
          else: {[dot | kept], gone}
      end)

    select(live, split)
  end

  defp filter(%{live: live}, %{history: h, live: other}) do
    select(live, split(Map.keys(live), h, other, [], []))
  end

  defp select(live, partition) do
    case partition do
      {_, []} -> live
      {[], _} -> %{}
      {_, gone} when length(gone) * 2 < map_size(live) -> Map.drop(live, gone)
      {kept, _} -> :maps.with(kept, live)
    end
  end

  defp split([], _, _, kept, gone), do: {kept, gone}

  defp split([{_, _, height} = dot | rest], prefix, other, kept, gone) when is_integer(prefix) do
    if height <= prefix and not Map.has_key?(other, dot),
      do: split(rest, prefix, other, kept, [dot | gone]),
      else: split(rest, prefix, other, [dot | kept], gone)
  end

  defp split([{_, _, h} = dot | rest], {prefix, tail, history} = bounds, other, kept, gone) do
    seen = h <= prefix or (h >= tail and History.contains?(history, dot, :any))

    if seen and not Map.has_key?(other, dot),
      do: split(rest, bounds, other, kept, [dot | gone]),
      else: split(rest, bounds, other, [dot | kept], gone)
  end

  defp split([dot | rest], {own, peer} = clouds, other, kept, gone) do
    key = History.key(dot)

    if (MapSet.member?(own, key) and not MapSet.member?(peer, key)) or Map.has_key?(other, dot),
      do: split(rest, clouds, other, [dot | kept], gone),
      else: split(rest, clouds, other, kept, [dot | gone])
  end

  defp split([dot | rest], h, other, kept, gone) do
    if History.contains?(h, dot, :any) and not Map.has_key?(other, dot),
      do: split(rest, h, other, kept, [dot | gone]),
      else: split(rest, h, other, [dot | kept], gone)
  end
end
