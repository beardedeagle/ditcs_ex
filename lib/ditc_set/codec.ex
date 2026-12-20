defmodule DITCSet.Codec do
  @moduledoc """
  Canonical paper v1 for explicit dots and library profiles v2 through v5 for compact regions.
  All encode byte strings. None can carry writable authority. Decode requires
  an application verifier for the exact bytes, expected scope and intended use.
  See the README for the compact layout and resource limits.
  """
  import Bitwise
  alias DITCSet.{History, Positions, Region, Token}
  @compile {:inline, right?: 2, midpoint: 4}
  @empty {0, []}
  @bytes 1_048_576
  @entries 16_384
  @depth 512
  @groups 128
  @work 2_000_000
  @type purpose :: :record | :delta | :token
  @type verifier :: (binary(), DITCSet.scope(), purpose() -> term())
  @type data :: DITCSet.t() | Token.t()
  @type error ::
          {:error, :invalid_input | :malformed | :kind | :version | :limit | :scope | :untrusted}

  @doc """
  Encode a trusted local record, write or clear delta, or read token.
  Keep existing v1–v4 encodings. If v2 exceeds the byte limit and v4 cannot
  fit, try v5 with expanded gap and length pairs. Return a limit error if
  no permitted profile fits. Check peer support before publishing.
  """
  @spec encode(data()) :: {:ok, binary()} | error()
  def encode(%type{scope: {n, k, i}, history: h} = value) when type in [DITCSet, Token] do
    kind = if type == Token, do: 2, else: 1

    {version, tree, cost} =
      case h.region do
        {0, []} ->
          {1, [], 1}

        region ->
          version = profile(region)
          {bytes, _, cost} = emit_region(region, 0, @entries, version, @empty)
          {version, bytes, cost}
      end

    count = MapSet.size(h.cloud)
    limit(count, @entries)
    check_work(count, cost)
    cloud = Enum.map(Enum.sort(h.cloud), &emit_dot/1)

    bindings =
      case value do
        %Token{} ->
          []

        %DITCSet{live: live} ->
          size = limit(map_size(live), @entries)
          check_work(size, cost)
          [uint(size), Enum.map(Enum.sort(live), fn {d, v} -> [emit_dot(d), string(v)] end)]
      end

    header = [kind, string(n), string(k), string(i)]
    body = [uint(count), cloud, bindings]
    packet = [version, header, tree, body]

    case :erlang.iolist_size(packet) do
      size when size <= @bytes -> {:ok, IO.iodata_to_binary(packet)}
      _ when version == 2 -> fallback(value, header, body)
      _ -> fail(:limit)
    end
  catch
    {:codec, reason} -> {:error, reason}
  end

  def encode(_), do: {:error, :invalid_input}

  # Only a complete v2 byte overflow reaches the fallback profiles.
  defp fallback(value, header, body) do
    fixed = 1 + :erlang.iolist_size([header, body])

    case factored(value, fixed) do
      :limit ->
        # The expanded v2 tree already passed the entry and probe limits.
        {tree, _, _} = emit_region(value.history.region, 0, @entries, 5, @empty)
        limit(fixed + :erlang.iolist_size(tree), @bytes)
        {:ok, IO.iodata_to_binary([5, header, tree, body])}

      compact ->
        {:ok, IO.iodata_to_binary([4, header, compact, body])}
    end
  end

  # The sender and the v5 reader must agree on every v4 constraint,
  # including both collection sizes and the ancestor work budget.
  defp factored(%{history: h} = value, fixed) do
    {compact, left, cost} = emit_region(h.region, 0, @entries, 3, @empty)
    size = limit(:erlang.iolist_size(compact), @bytes - fixed)
    validate_fallback(h.region, left, size)
    check_work(MapSet.size(h.cloud), cost)
    check_work(map_size(Map.get(value, :live, %{})), cost)
    compact
  catch
    {:codec, :limit} -> :limit
  end

  # Reserve the represented nodes/runs and integer octets for the extra
  # projection pass before testing any ancestor claims.
  defp validate_fallback(region, left, size) do
    validate_path(region, nil, 0, @work - (@entries - left) - size)
  end

  # Count v2 entries without expanding the product. Adding a disjoint run
  # starts a component unless it starts at one. Each adjacent endpoint
  # removes one component. A prefix is free in the v2 run count.
  defp profile(tree) do
    if projected(tree, 0, 0, %{}) > @entries do
      validate_path(tree, nil, 0, @work)
      3
    else
      2
    end
  end

  defp projected({:band, _, _, pair}, d, n, e), do: projected(pair, d, n, e)

  defp projected({:columns, _, _, _} = t, d, n, e), do: projected(Region.open_columns(t), d, n, e)

  defp projected({:layer, _, _, _} = mask, d, n, edges),
    do: projected(Region.unpack(mask), d, n, edges)

  defp projected({n, _} = leaf, _, 0, edges) when is_integer(n) and map_size(edges) == 0,
    do: 1 + Region.run_count(leaf)

  defp projected({n, _} = leaf, depth, count, edges) when is_integer(n) do
    limit(depth, @depth)
    1 + count + Region.run_count(leaf) - joins(leaf, edges)
  end

  defp projected({l, r}, depth, count, edges) do
    limit(depth + 1, @depth)
    1 + projected(l, depth + 1, count, edges) + projected(r, depth + 1, count, edges)
  end

  defp projected({local, l, r}, depth, count, edges) do
    count = count + Region.run_count(local) - joins(local, edges)

    next =
      Enum.reduce(Region.intervals(local), edges, fn {a, b}, acc ->
        acc |> Map.put({:start, a}, 1) |> Map.put({:end, b}, 1)
      end)

    projected({l, r}, depth, count, next)
  end

  defp joins(_, edges) when map_size(edges) == 0, do: 0

  defp joins(local, edges) do
    Enum.reduce(Region.intervals(local), 0, fn {a, b}, n ->
      n + Map.get(edges, {:end, a - 1}, 0) + Map.get(edges, {:start, b + 1}, 0)
    end)
  end

  # Validate factored ancestor claims. The projected v2 count itself is
  # linear in represented entries, even on a long spine of prefixes.
  defp validate_path({:band, _, _, pair}, p, c, r), do: validate_path(pair, p, c, r)

  defp validate_path({:columns, _, _, _} = t, p, c, r),
    do: validate_path(Region.factor_columns(t), p, c, r)

  defp validate_path({:layer, _, _, _} = mask, p, c, r),
    do: validate_path(Region.unpack(mask), p, c, r)

  defp validate_path(t, parents, cost, remaining) do
    local = Region.cover(t)
    runs = Region.run_count(local)
    work = limit((runs + 1) * cost, remaining)

    if parents, do: validate_disjoint(local, parents)

    case t do
      {n, _} when is_integer(n) ->
        remaining - work

      {l, r} ->
        validate_pair(l, r, parents, cost, remaining - work)

      {_, l, r} ->
        next = cost + 1 + bit_width(runs)
        validate_pair(l, r, Region.inherit(parents, local), next, remaining - work)
    end
  end

  defp validate_disjoint(local, parents) do
    Enum.each(Region.intervals(local), fn {lo, hi} ->
      if Region.intersects?(parents, lo, hi), do: fail(:malformed)
    end)
  end

  defp validate_pair(l, r, parents, cost, remaining) do
    rest = validate_path(l, parents, cost, remaining)
    validate_path(r, parents, cost, rest)
  end

  defp bit_width(0), do: 0
  defp bit_width(n), do: 1 + bit_width(n >>> 1)

  defp emit_region({:band, _, _, pair}, d, b, v, i), do: emit_region(pair, d, b, v, i)

  defp emit_region({:columns, _, _, _} = t, d, b, 3, i) do
    {tree, _} = factor_columns(t, b)
    emit_region(tree, d, b, 3, i)
  end

  defp emit_region({:columns, _, _, _} = t, d, b, v, i),
    do: emit_region(Region.open_columns(t), d, b, v, i)

  defp emit_region({:layer, _, _, _} = mask, d, b, v, i),
    do: emit_region(Region.unpack(mask), d, b, v, i)

  defp emit_region(@empty, depth, budget, _, @empty) do
    limit(1, budget)
    {<<0, 0, 0>>, budget - 1, depth + 1}
  end

  defp emit_region({n, [{lo, hi}]}, depth, budget, v, @empty) when v != 5 do
    limit(2, budget)
    {[0, uint(n), 1, uint(lo), uint(hi)], budget - 2, depth + 2}
  end

  defp emit_region({n, _} = leaf, depth, budget, v, inherited) when is_integer(n) do
    limit(depth, @depth)
    {bytes, rest, count} = emit_cover(Region.combine(inherited, leaf), budget, v)
    {[0, bytes], rest, depth + count + 1}
  end

  defp emit_region({local, l, r}, depth, budget, v, inherited) when v in [2, 5],
    do: emit_region({l, r}, depth, budget, v, Region.combine(inherited, local))

  defp emit_region({local, l, r}, depth, budget, 3, _) do
    {bytes, budget, count} = emit_cover(local, budget, 3)
    {children, rest, cost} = emit_children({l, r}, depth, budget, 3, @empty, [2, bytes])
    {children, rest, cost + count + 1}
  end

  defp emit_region({l, r}, depth, budget, v, inherited) do
    limit(1, budget)
    emit_children({l, r}, depth, budget - 1, v, inherited, 1)
  end

  defp emit_children({a, b}, depth, budget, v, inherited, tag) do
    limit(depth + 1, @depth)
    {l, left, x} = emit_region(a, depth + 1, budget, v, inherited)
    {r, left, y} = emit_region(b, depth + 1, left, v, inherited)
    {[tag, l, r], left, max(x, y)}
  end

  # Full factoring can turn a short column spine into a quadratic number
  # of runs. Once a pair is lifted, its two child labels are final. Charge
  # those tags and runs before letting a v5 input grow another level.
  defp factor_columns({:columns, side, sibling, child}, budget) do
    limit(2, budget)
    {child, budget} = factor_columns(child, budget - 2)
    {sibling, budget} = factor_columns(sibling, budget)
    tree = Region.factor_columns({:columns, side, sibling, child})

    {left, right} =
      case tree do
        {_, l, r} -> {l, r}
        {l, r} -> {l, r}
      end

    count = Region.run_count(Region.cover(left)) + Region.run_count(Region.cover(right))
    {tree, budget - limit(count, budget)}
  end

  defp factor_columns(tree, budget), do: {tree, budget}

  defp emit_cover({base, _} = leaf, budget, version) do
    count = limit(Region.run_count(leaf), budget - 1)

    bytes = [
      uint(base),
      uint(count),
      emit_runs(version, leaf)
    ]

    {bytes, budget - count - 1, count}
  end

  defp emit_runs(5, {base, _} = leaf) do
    {runs, _} =
      Enum.map_reduce(Region.runs(leaf), base, fn {lo, hi}, prev ->
        {[uint(lo - prev - 1), uint(hi - lo + 1)], hi}
      end)

    runs
  end

  defp emit_runs(_, leaf), do: Enum.map(Region.entries(leaf), &emit_run/1)

  defp emit_run({a, b}), do: [uint(a), uint(b)]

  defp emit_run(h) do
    bytes = uint(h)
    [bytes, bytes]
  end

  defp emit_dot({_, x, h}) do
    q = limit(bit_size(x), @depth)
    [uint(q), <<x::bitstring, 0::size(padding(q))>>, uint(h)]
  end

  defp padding(q), do: rem(8 - rem(q, 8), 8)
  defp string(bytes), do: [uint(limit(byte_size(bytes), @bytes)), bytes]
  defp uint(n) when n >= 1 <<< (7 * @groups), do: fail(:limit)
  defp uint(n) when n < 128, do: n
  defp uint(n), do: [128 ||| (n &&& 127), uint(n >>> 7)]

  @doc """
  Parse a bounded canonical packet. The verifier must return exactly `:ok`
  for an authenticated origin, scope, purpose and all binding and coverage
  claims. Its own exceptions propagate. A record and delta share wire kind 1.
  """
  @spec decode(binary(), DITCSet.scope(), purpose(), verifier()) :: {:ok, data()} | error()
  def decode(bytes, expected, purpose, verify) when is_binary(bytes) and is_function(verify, 3) do
    limit(byte_size(bytes), @bytes)
    value = parse(bytes, expected, purpose)
    if verify.(bytes, expected, purpose) == :ok, do: {:ok, value}, else: {:error, :untrusted}
  catch
    {:codec, reason} -> {:error, reason}
  end

  def decode(_, _, _, _), do: {:error, :invalid_input}

  defp parse(<<version, kind, tail::binary>> = packet, expected, purpose) do
    if version not in [1, 2, 3, 4, 5], do: fail(:version)

    unless (kind == 1 and purpose in [:record, :delta]) or (kind == 2 and purpose == :token),
      do: fail(:kind)

    {n, tail} = read_string(tail)
    {k, tail} = read_string(tail)
    {i, tail} = read_string(tail)
    scope = {n, k, i}
    if scope != expected, do: fail(:scope)

    header_size = byte_size(packet) - byte_size(tail)
    {region, cost, body} = region(version, tail, byte_size(packet))

    {dots, tail, last} =
      entries(
        body,
        n,
        cost,
        [],
        fn d, t, dots, path ->
          if covered?(region, d, path), do: fail(:malformed)
          {[History.key(d) | dots], t}
        end,
        region
      )

    value = read_body(kind, tail, scope, decoded_history(region, dots, last), cost)
    if version == 5, do: require_gaps(value, header_size + byte_size(body))
    value
  end

  defp parse(_, _, _), do: fail(:malformed)

  defp decoded_history(region, [], _), do: %History{region: region}

  defp decoded_history(region, dots, last) do
    # Dot order puts the origin first. When it is also last the
    # secondary index is necessarily empty.
    points = if origin_only?(last), do: %{}, else: point_index(dots)
    %History{region: region, cloud: MapSet.new(dots), positions: points}
  end

  # Dots have passed the strict single-scope wire ordering check. They
  # arrive here in reverse order, so prepending builds ascending point
  # lists at each height. The origin, if present, sorts before all other
  # points and requires no secondary entry.
  defp point_index(dots) do
    group(dots, %{}, false)
  end

  defp group([], index, false), do: index
  defp group([], index, true), do: :maps.map(&build/2, index)
  defp group([{_, <<>>, _} | _], index, many), do: group([], index, many)

  defp group([{_, point, height} | rest], index, many) do
    case index do
      %{^height => old} when is_bitstring(old) ->
        group(rest, %{index | height => [point, old]}, true)

      %{^height => points} ->
        group(rest, %{index | height => [point | points]}, true)

      _ ->
        group(rest, Map.put(index, height, point), many)
    end
  end

  defp build(_, point) when is_bitstring(point), do: point

  # For just two points the normal split needs no midpoint boundaries.
  defp build(height, [left, right]) do
    %{^height => pair} = Positions.put(%{height => left}, {<<>>, right, height})
    pair
  end

  defp build(_, points) do
    sorted = List.to_tuple(points)
    subtree(sorted, 0, tuple_size(sorted) - 1, 0)
  end

  # Sorted points in a single cell split monotonically by the next bit.
  # Check the two endpoints before searching for a boundary. This skips
  # full-prefix comparisons and leaves singleton points inline.
  # A cell with m points needs at most m probes. At least m-1 points
  # still have a real bit here, since only the left endpoint may end early.
  defp subtree(points, first, first, _), do: elem(points, first)

  defp subtree(points, first, last, depth) do
    cond do
      not right?(elem(points, last), depth) ->
        {subtree(points, first, last, depth + 1), nil}

      right?(elem(points, first), depth) ->
        {nil, subtree(points, first, last, depth + 1)}

      true ->
        split = midpoint(points, first, last, depth)
        {subtree(points, first, split - 1, depth + 1), subtree(points, split, last, depth + 1)}
    end
  end

  defp midpoint(_, left, right, _) when right == left + 1, do: right

  defp midpoint(points, left, right, depth) do
    index = div(left + right, 2)

    if right?(elem(points, index), depth),
      do: midpoint(points, left, index, depth),
      else: midpoint(points, index, right, depth)
  end

  # Canonical dyadic coordinates continue with zeros after their last bit.
  defp right?(point, depth) when depth >= bit_size(point), do: false

  defp right?(point, depth) do
    <<_::size(^depth), side::1, _::bitstring>> = point
    side == 1
  end

  defp region(1, tail, _), do: {@empty, 1, tail}

  defp region(v, tail, size) do
    {tree, left, cost, rest} = read_region(tail, 0, @entries, if(v == 4, do: 3, else: v))
    if tree == @empty, do: fail(:malformed)

    case v do
      expanded when expanded in [2, 5] -> :ok
      3 -> if profile(tree) != 3, do: fail(:malformed)
      4 -> require_fallback(tree, left, byte_size(tail) - byte_size(rest), size)
    end

    {tree, cost, rest}
  end

  defp require_gaps(value, fixed) do
    if fixed + expanded_size(value.history.region, %{}, 0, 1) <= @bytes or
         factored(value, fixed) != :limit,
       do: fail(:malformed)
  end

  defp require_fallback(tree, left, compact, size) do
    if profile(tree) != 2, do: fail(:malformed)
    validate_fallback(tree, left, compact)
    if size - compact + expanded_size(tree, %{}, 0, 1) <= @bytes, do: fail(:malformed)
  end

  # Sum the exact v2 leaf lengths without building expanded leaves. Start
  # with the one-byte empty prefix. A run starting at one replaces it.
  # Adjacent disjoint intervals lose both interior endpoints and one run.
  defp expanded_size({:band, _, _, pair}, e, c, b), do: expanded_size(pair, e, c, b)

  defp expanded_size({:columns, _, _, _} = tree, e, c, b),
    do: expanded_size(Region.open_columns(tree), e, c, b)

  defp expanded_size({:layer, _, _, _} = mask, e, c, b),
    do: expanded_size(Region.unpack(mask), e, c, b)

  defp expanded_size({l, r}, edges, count, bytes) when not is_integer(l) do
    1 + expanded_size(l, edges, count, bytes) + expanded_size(r, edges, count, bytes)
  end

  defp expanded_size(tree, edges, count, bytes) do
    {edges, count, bytes} =
      Enum.reduce(Region.intervals(Region.cover(tree)), {edges, count, bytes}, &extend_size/2)

    case tree do
      {_, l, r} -> expanded_size({l, r}, edges, count, bytes)
      _ -> 1 + width(count) + bytes
    end
  end

  defp extend_size({a, b}, {edges, n, size}) do
    lo = width(a)
    hi = width(b)

    {runs, first} =
      case Map.get(edges, {:end, a - 1}) do
        nil when a == 1 -> {n, -1}
        nil -> {n + 1, lo}
        left -> {n, -left}
      end

    next = edges |> Map.put({:start, a}, lo) |> Map.put({:end, b}, hi)

    case Map.get(edges, {:start, b + 1}) do
      nil -> {next, runs, size + first + hi}
      right -> {next, runs - 1, size + first - right}
    end
  end

  defp width(n) when n < 128, do: 1
  defp width(n), do: 1 + width(n >>> 7)

  defp read_body(2, tail, scope, history, _) do
    finish(tail)
    %Token{scope: scope, history: history}
  end

  defp read_body(1, tail, {n, _, _} = scope, history, cost) do
    {live, tail, last} =
      entries(
        tail,
        n,
        cost,
        %{},
        fn d, t, live, path ->
          unless MapSet.member?(history.cloud, History.key(d)) or
                   covered?(history.region, d, path),
                 do: fail(:malformed)

          {payload, rest} = read_string(t)
          {Map.put(live, d, payload), rest}
        end,
        history.region
      )

    finish(tail)

    # Canonical order proves uniqueness and every live key passed
    # membership. Equal cardinality then proves identical point domains.
    cond do
      origin_only?(last) ->
        DITCSet.record(scope, history, live, %{})

      history.region == @empty and map_size(live) == MapSet.size(history.cloud) ->
        DITCSet.record(scope, history, live, history.positions)

      true ->
        DITCSet.record(scope, history, live)
    end
  end

  defp origin_only?(nil), do: true
  defp origin_only?({_, x, _}), do: x == <<>>

  defp covered?(@empty, _, _), do: false
  defp covered?(region, {_, x, h}, :direct), do: Region.contains?(region, x, h, :any)
  defp covered?(_, {_, _, h}, path), do: Region.on_path?(path, h)

  # Wire order groups equal points. Only build the index on a second
  # query. A one-cell region is already indexed.
  defp cursor({base, _} = leaf, _, _, _) when is_integer(base), do: {:direct, leaf}
  defp cursor(tree, {_, x, _}, x, :direct), do: Region.path(tree, x)
  defp cursor(tree, {_, x, _}, x, path), do: {path, tree}
  defp cursor(tree, _, _, _), do: {:direct, tree}

  defp entries(bytes, n, cost, acc, insert, region) do
    {count, tail} = number(bytes)
    limit(count, @entries)
    check_work(count, cost)
    tree = if count < 2 or Region.shallow?(region), do: @empty, else: region
    read_entries(count, tail, n, nil, acc, insert, tree, :direct)
  end

  defp read_entries(0, tail, _, last, acc, _, _, _), do: {acc, tail, last}

  defp read_entries(count, bytes, n, last, acc, insert, region, path) do
    {q, tail} = number(bytes)
    limit(q, @depth)
    pad = padding(q)

    case tail do
      <<x::bitstring-size(^q), 0::size(^pad), rest::binary>> ->
        unless DITCSet.Tree.point?(x), do: fail(:malformed)
        {h, tail} = number(rest)
        d = {n, x, h}
        if h == 0 or (last != nil and d <= last), do: fail(:malformed)
        {path, region} = cursor(region, last, x, path)
        {acc, tail} = insert.(d, tail, acc, path)
        read_entries(count - 1, tail, n, d, acc, insert, region, path)

      _ ->
        fail(:malformed)
    end
  end

  defp read_region(_, _, budget, _) when budget < 1, do: fail(:limit)

  defp read_region(<<0, 0, 0, tail::binary>>, depth, budget, _),
    do: {@empty, budget - 1, depth + 1, tail}

  defp read_region(<<0, tail::binary>>, depth, budget, version) do
    {leaf, remaining, count, tail} = read_cover(tail, budget, version)
    {leaf, remaining, depth + count + 1, tail}
  end

  defp read_region(<<1, tail::binary>>, depth, budget, version) do
    read_children(tail, depth, budget - 1, version, @empty)
  end

  defp read_region(<<2, tail::binary>>, depth, budget, 3) do
    {local, budget, count, tail} = read_cover(tail, budget, 3)
    if local == @empty, do: fail(:malformed)
    {tree, rest, cost, tail} = read_children(tail, depth, budget, 3, local)
    {tree, rest, cost + count + 1, tail}
  end

  defp read_region(_, _, _, _), do: fail(:malformed)

  defp read_cover(bytes, budget, version) do
    {base, tail} = number(bytes)
    {count, tail} = number(tail)
    limit(count, budget - 1)
    {runs, tail} = read_runs(count, tail, base, [], version)
    {Region.from_entries(base, runs), budget - count - 1, count, tail}
  end

  defp read_children(bytes, depth, budget, v, local) do
    limit(depth + 1, @depth)
    {l, budget, x, tail} = read_region(bytes, depth + 1, budget, v)
    {r, budget, y, tail} = read_region(tail, depth + 1, budget, v)
    {decoded_branch(v, local, l, r), budget, max(x, y), tail}
  end

  defp decoded_branch(v, _, l, r) when v in [2, 5] do
    if is_integer(elem(l, 0)) and l == r, do: fail(:malformed)
    Region.expanded_branch(l, r)
  end

  defp decoded_branch(3, local, l, r) do
    if (l == @empty and r == @empty) or
         Region.common?(Region.cover(l), Region.cover(r)),
       do: fail(:malformed)

    Region.node(local, l, r)
  end

  defp read_runs(0, tail, _, acc, _), do: {Enum.reverse(acc), tail}

  defp read_runs(n, bytes, prev, acc, version) do
    {first, tail} = number(bytes)
    {second, tail} = number(tail)
    {lo, hi} = endpoints(version, prev, first, second)
    entry = if lo == hi, do: lo, else: {lo, hi}
    read_runs(n - 1, tail, hi, [entry | acc], version)
  end

  # Two valid integers can still take the accumulated endpoint out of range.
  defp endpoints(5, prev, gap, length) do
    if gap == 0 or length == 0, do: fail(:malformed)
    {prev + gap + 1, limit(prev + gap + length, (1 <<< (7 * @groups)) - 1)}
  end

  defp endpoints(_, prev, lo, hi) do
    if lo <= prev + 1 or hi < lo, do: fail(:malformed)
    {lo, hi}
  end

  defp read_string(bytes) do
    {size, tail} = number(bytes)
    limit(size, @bytes)

    case tail do
      <<s::binary-size(^size), rest::binary>> -> {detach(s), rest}
      _ -> fail(:malformed)
    end
  end

  # Small heap binaries are already detached. Limit extra copying when
  # decoding a large population of similarly sized payloads.
  defp detach(s) when byte_size(s) > 64 and byte_size(s) <= 4096 do
    backing = :binary.referenced_byte_size(s)
    if backing >= 65_536 and backing >= 16 * byte_size(s), do: :binary.copy(s), else: s
  end

  defp detach(s), do: s

  defp number(<<n, rest::binary>>) when n < 128, do: {n, rest}

  defp number(<<1::1, lo::7, hi, rest::binary>>) when hi in 1..127,
    do: {lo + (hi <<< 7), rest}

  defp number(bytes), do: number(bytes, 0, 0)
  defp number(_, _, shift) when shift >= 7 * @groups, do: fail(:limit)
  defp number(<<0, _::binary>>, _, shift) when shift > 0, do: fail(:malformed)

  defp number(<<more::1, group::7, tail::binary>>, acc, shift) do
    n = acc ||| group <<< shift
    if more == 0, do: {n, tail}, else: number(tail, n, shift + 7)
  end

  defp number(<<>>, _, _), do: fail(:malformed)

  defp check_work(count, cost), do: limit(count * cost, @work)
  defp limit(n, max) when n <= max, do: n
  defp limit(_, _), do: fail(:limit)
  defp finish(<<>>), do: :ok
  defp finish(_), do: fail(:malformed)
  @spec fail(atom()) :: no_return()
  defp fail(reason), do: throw({:codec, reason})
end
