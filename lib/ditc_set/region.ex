defmodule DITCSet.Region do
  @moduledoc false
  alias DITCSet.{Blocks, Tree}

  # A node stores exactly the coverage common to its whole cell, minus
  # ancestors. Children are disjoint from this cover and from each other
  # at their roots. Omit an empty branch cover and collapse empty children.
  @empty {0, []}
  @type run :: {pos_integer(), pos_integer()}
  @compile {:inline, at: 2, low: 1, high: 1, pair: 1, compact: 1, indexed_runs: 1}
  @block 128
  @bulk_ratio 8
  @column_runs 4
  @typep blocks :: Blocks.t()
  @type cover :: {non_neg_integer(), [run()] | tuple() | blocks()}
  @typep cells :: 0 | 1 | {cells(), cells()}
  @type t ::
          {:columns, 0 | 1, t(), t()}
          | {:band, pos_integer(), pos_integer(), {t(), t()}}
          | {:layer, pos_integer(), cells(), cells()}
          | cover()
          | {t(), t()}
          | {cover(), t(), t()}

  def cover({:columns, _, p, child}), do: column_cover(child, cover(p))
  def cover({:band, _, _, _}), do: @empty
  def cover({:layer, _, _, _}), do: @empty
  def cover({base, _} = leaf) when is_integer(base), do: leaf
  def cover({local, _, _}), do: local
  def cover({_, _}), do: @empty

  defp column_cover({:columns, _, p, child}, q),
    do: column_cover(child, intersection(cover(p), q))

  defp column_cover(t, p), do: intersection(cover(t), p)

  defp children({:columns, _, _, _} = tree), do: open_columns(tree)
  defp children({:band, _, _, pair}), do: pair
  defp children({:layer, h, l, r}), do: {layer_view(l, h), layer_view(r, h)}
  defp children({base, _}) when is_integer(base), do: {@empty, @empty}
  defp children({_, l, r}), do: {l, r}
  defp children(pair), do: pair

  def node(local, @empty, @empty), do: local
  def node(@empty, l, r), do: {layer(l), layer(r)}
  def node(local, l, r), do: {local, layer(l), layer(r)}

  # Spatial bits are primary data. A partial layer contains its one
  # height exactly on the marked cells. No descendant carries a bound.
  defp layer({l, r} = tree) when is_tuple(l) and l != @empty and r != @empty do
    with {h, a} <- cells(l), {^h, b} <- cells(r) do
      {:layer, h, a, b}
    else
      _ -> band(tree)
    end
  end

  defp layer({@empty, {:layer, h, a, b}}), do: {:layer, h, 0, {a, b}}
  defp layer({{:layer, h, a, b}, @empty}), do: {:layer, h, {a, b}, 0}

  # Pack two unary edges at a time, then extend a mask in one step.
  # Stop at the immediate grandchild. A failed test must not rescan
  # a growing spine of nonsingleton intervals on every ascent.
  defp layer({@empty, r} = t), do: unary(t, r, 1)
  defp layer({l, @empty} = t), do: unary(t, l, 0)
  defp layer(t), do: t

  # Keep the children intact. Bounds apply to *all* residual coverage
  # and are combined only from exact local information on the way up.
  defp band({l, r} = tree) do
    with {a, b} <- bounds(l), {c, d} <- bounds(r) do
      {:band, min(a, c), max(b, d), tree}
    else
      _ -> tree
    end
  end

  # A single empty sibling does not enlarge a leaf's bounds. Do not
  # descend through unbounded unary paths while building the index.
  defp bounds({@empty, {p, _} = leaf}) when is_integer(p), do: bounds(leaf)
  defp bounds({{p, _} = leaf, @empty}) when is_integer(p), do: bounds(leaf)
  defp bounds({:band, a, b, _}), do: {a, b}
  defp bounds({:layer, h, _, _}), do: {h, h}
  defp bounds({p, []}) when is_integer(p) and p > 0, do: {1, p}
  defp bounds({0, [{a, b}]}), do: {a, b}
  defp bounds({p, [{_, b}]}) when is_integer(p), do: {1, b}

  defp bounds({p, runs}) when is_integer(p) and not is_list(runs),
    do: {if(p > 0, do: 1, else: low(at(runs, 0))), Blocks.high(runs)}

  defp bounds(_), do: nil

  defp unary(tree, {l, r} = child, side)
       when (l == @empty and is_integer(elem(r, 0))) or
              (r == @empty and is_integer(elem(l, 0))) do
    case cells(child) do
      {h, bits} when side == 0 -> {:layer, h, bits, 0}
      {h, bits} -> {:layer, h, 0, bits}
      nil -> tree
    end
  end

  defp unary(tree, _, _), do: tree

  defp cells({:layer, h, a, b}), do: {h, {a, b}}
  defp cells({1, []}), do: {1, 1}
  defp cells({0, [{h, h}]}), do: {h, 1}

  defp cells({@empty, r}) do
    with {h, b} <- cells(r), do: {h, {0, b}}
  end

  defp cells({l, @empty}) do
    with {h, a} <- cells(l), do: {h, {a, 0}}
  end

  defp cells(_), do: nil

  defp layer_view({0, 1}, h), do: {@empty, restore_layer(1, h)}
  defp layer_view({1, 0}, h), do: {restore_layer(1, h), @empty}
  defp layer_view(bits, h), do: restore_layer(bits, h)

  defp restore_layer(0, _), do: @empty
  defp restore_layer(1, 1), do: {1, []}
  defp restore_layer(1, h), do: {0, [{h, h}]}
  defp restore_layer({l, r}, h), do: {:layer, h, l, r}

  def unpack({:layer, h, l, r}), do: {unpack_cells(l, h), unpack_cells(r, h)}
  defp unpack_cells({l, r}, h), do: {unpack_cells(l, h), unpack_cells(r, h)}
  defp unpack_cells(bit, h), do: restore_layer(bit, h)

  defp in_cells?(n, _) when is_integer(n), do: n == 1

  defp in_cells?(mask, x) do
    {side, rest} = Tree.next(x)
    in_cells?(elem(mask, side), rest)
  end

  # Adjacent complete columns need no residual lists. Retain each prefix
  # directly and the opposite column once. A branch stores absolute
  # children relative to the same outside ancestry. Lifting out of a
  # column group must first restore the disjoint labels.
  def open_columns({:columns, 0, sibling, child}), do: {child, sibling}
  def open_columns({:columns, 1, sibling, child}), do: {sibling, child}

  def factor_columns({:columns, side, sibling, child}) do
    lift_sibling(factor_columns(child), factor_columns(sibling), side)
  end

  def factor_columns(t), do: t

  # The outside cover is common to both children. Within the group,
  # siblings are complete columns, including holes and extra high runs.
  # A split tip can carry a common fragmented cover plus residual
  # leaf exceptions. Restrict the shortcut to prefix-free residuals.
  # A positive residual base can change the lift on re-encoding.
  defp columns({base, runs} = tree, sibling, side) when is_integer(base),
    do: choose_columns(tree, runs, sibling, side)

  defp columns({{_, runs}, {0, _}, {0, _}} = tree, {_, []} = sibling, side),
    do: choose_columns(tree, runs, sibling, side)

  defp columns(tree, sibling, side), do: lift_sibling(tree, sibling, side)

  defp choose_columns(tree, runs, sibling, side) do
    {p, _} = cover(sibling)

    if p > 0 and not is_list(runs) and Blocks.count(runs) >= @column_runs and
         p >= high(at(runs, @column_runs - 1)),
       do: {:columns, side, sibling, tree},
       else: lift_sibling(tree, sibling, side)
  end

  defp lift_sibling(tree, {p, []}, side), do: lift_prefix(tree, p, side)
  defp lift_sibling(tree, sibling, 0), do: branch(@empty, tree, sibling)
  defp lift_sibling(tree, sibling, 1), do: branch(@empty, sibling, tree)

  defp overlay(tree, leaf) do
    {l, r} = open_columns(tree)
    expanded_branch(union(l, leaf), union(r, leaf))
  end

  defp replace_cover({:columns, _, _, _} = tree, local),
    do: replace_cover(factor_columns(tree), local)

  defp replace_cover(tree, local) do
    {l, r} = children(tree)
    node(local, l, r)
  end

  # A small cover needs no directory.
  def leaf(base, [_, _ | _] = runs), do: from_entries(base, Enum.map(runs, &compact/1))
  def leaf(base, runs), do: {base, runs}

  # Singleton intervals take one integer slot. Keep both endpoints of
  # longer runs, with no bound on height or width.
  defp compact({h, h}), do: h
  defp compact(range), do: range
  defp pair(h) when is_integer(h), do: {h, h}
  defp pair(range), do: range
  defp low({a, _}), do: a
  defp low(h), do: h
  defp high({_, b}), do: b
  defp high(h), do: h

  def from_entries(base, []), do: {base, []}
  def from_entries(base, [x]), do: {base, [pair(x)]}

  def from_entries(base, runs), do: {base, Blocks.from_list(runs)}

  def entries({_, t}) when is_tuple(t), do: Tuple.to_list(t)

  def entries({_, blocks}) when is_map(blocks),
    do: Blocks.prepend(blocks, [], fn t, _, acc -> Tuple.to_list(t) ++ acc end)

  def entries({_, list}), do: list

  def runs({_, t}) when is_tuple(t), do: prepend(t, tuple_size(t), [])
  def runs({_, blocks}) when is_map(blocks), do: Blocks.prepend(blocks, [], &prepend/3)
  def runs({_, list}), do: list

  defp prepend(_, 0, acc), do: acc
  defp prepend(block, n, acc), do: prepend(block, n - 1, [pair(elem(block, n - 1)) | acc])

  def intervals({0, _} = leaf), do: runs(leaf)
  def intervals({base, _} = leaf), do: [{1, base} | runs(leaf)]

  defp pack([{1, base} | rest]), do: leaf(base, rest)
  defp pack(rest), do: leaf(0, rest)

  # Only one nonempty cell, containing a single height. This says
  # nothing about how many actual witnesses might be in that cell.
  def single_height({:layer, h, l, r}), do: single_cell({l, r}, h)
  def single_height({1, []}), do: 1
  def single_height({0, [{h, h}]}), do: h
  def single_height({@empty, r}), do: single_height(r)
  def single_height({l, @empty}), do: single_height(l)
  def single_height(_), do: nil

  defp single_cell({l, 0}, h), do: single_cell(l, h)
  defp single_cell({0, r}, h), do: single_cell(r, h)
  defp single_cell(1, h), do: h
  defp single_cell(_, _), do: nil

  def contains?(tree, x, h, probe \\ :any)

  def contains?({:band, _, _, pair}, x, h, probe), do: contains?(pair, x, h, probe)

  def contains?({:columns, side, p, child}, x, h, probe) do
    case Tree.next(x) do
      {^side, rest} -> contains?(child, rest, h, probe)
      _ when is_integer(elem(p, 0)) -> member?(p, h)
      {_, rest} -> contains?(p, rest, h, probe)
    end
  end

  def contains?({:layer, h, l, r}, x, height, _), do: height == h and in_cells?({l, r}, x)

  # A new witness usually lies beyond the indexed tail. For delayed
  # witnesses and ordinary membership keep the full binary search.
  def contains?({base, runs} = leaf, _, h, :issued) when is_integer(base) and not is_list(runs) do
    h <= Blocks.high(runs) and member?(leaf, h)
  end

  def contains?({base, _} = leaf, _, h, _) when is_integer(base), do: member?(leaf, h)

  def contains?({local, l, r}, x, h, probe),
    do: member?(local, h) or contains?({l, r}, x, h, probe)

  def contains?(pair, x, h, probe) do
    {side, rest} = Tree.next(x)
    contains?(elem(pair, side), rest, h, probe)
  end

  def member?({base, _}, h) when h <= base, do: h > 0
  def member?({_, []}, _), do: false
  def member?({_, [{lo, hi}]}, h), do: lo <= h and h <= hi

  def member?({_, blocks}, h) when is_map(blocks) do
    t = Blocks.select(blocks, h)
    search(t, h, 0, tuple_size(t))
  end

  def member?({_, t}, h), do: search(t, h, 0, tuple_size(t))

  defp search(_, _, i, i), do: false

  defp search(t, h, low, high) do
    mid = div(low + high, 2)
    run = elem(t, mid)

    cond do
      h < low(run) -> search(t, h, low, mid)
      h > high(run) -> search(t, h, mid + 1, high)
      true -> true
    end
  end

  # Build the complete footprint bottom-up from the original transition.
  # Keep the first changed cell's endpoint independently of any sibling lifts.
  def footprint(before, later, id) do
    {region, bits, height} = changed(before, later, id)
    {region, :erlang.list_to_bitstring(bits), height}
  end

  defp changed(_, _, 0), do: nil
  defp changed(a, b, _) when is_integer(a) and a === b, do: nil

  defp changed(a, b, _) when is_integer(a) and is_integer(b) and a < b,
    do: {insert(@empty, <<>>, a + 1, b), [], b}

  defp changed(a, b, id) do
    {left, right} = if id == 1, do: {1, 1}, else: id
    {l, r} = Tree.halves(a)
    {s, t} = Tree.halves(b)
    changed_children(changed(l, s, left), changed(r, t, right))
  end

  defp changed_children(nil, nil), do: nil
  defp changed_children(nil, {right, bits, h}), do: {{@empty, layer(right)}, [<<1::1>> | bits], h}

  defp changed_children({left, bits, h}, right) do
    bits = if bits == [], do: [], else: [<<0::1>> | bits]
    sibling = if right, do: elem(right, 0), else: @empty
    {branch(@empty, left, sibling), bits, h}
  end

  def insert(@empty, <<>>, 1, b), do: {b, []}
  def insert(@empty, <<>>, a, b), do: {0, [{a, b}]}

  def insert(@empty, <<0::1, rest::bitstring>>, a, b),
    do: {layer(insert(@empty, rest, a, b)), @empty}

  def insert(@empty, <<1::1, rest::bitstring>>, a, b),
    do: {@empty, layer(insert(@empty, rest, a, b))}

  def insert({:columns, _, _, _} = tree, path, a, b),
    do: union(tree, insert(@empty, path, a, b))

  def insert(tree, <<side::1, rest::bitstring>>, a, b) do
    {l, r} = pair = children(tree)
    child = insert(elem(pair, side), rest, a, b)
    if side == 0, do: branch(cover(tree), child, r), else: branch(cover(tree), l, child)
  end

  # A single fresh height is absent everywhere in the issued cell.
  # Carry it only while it also covers the entire opposite child.
  def add_fresh({:columns, _, _, _} = tree, delta, _), do: union(tree, delta)
  def add_fresh(@empty, delta, _), do: delta

  # After a join, even a root writer can have a fragmented record.
  # Its fresh height changes the local cover only.
  def add_fresh(tree, {base, _} = single, _) when is_integer(base),
    do: add_cover(tree, single)

  def add_fresh({old, @empty}, {single, @empty}, _)
      when is_integer(elem(old, 0)) and is_integer(elem(single, 0)),
      do: {combine(old, single), @empty}

  def add_fresh({@empty, old}, {@empty, single}, _)
      when is_integer(elem(old, 0)) and is_integer(elem(single, 0)),
      do: {@empty, combine(old, single)}

  def add_fresh(tree, delta, height) do
    case lift(tree, delta, height) do
      {:lift, rest, single} -> add_cover(rest, single)
      updated -> updated
    end
  end

  defp lift({:columns, _, _, _} = tree, delta, h), do: lift(factor_columns(tree), delta, h)
  defp lift(tree, {base, _} = single, _) when is_integer(base), do: {:lift, tree, single}
  defp lift(@empty, delta, _), do: delta
  defp lift(tree, {:layer, _, _, _} = delta, h), do: lift(tree, children(delta), h)
  defp lift(tree, {left, @empty}, h), do: descend(tree, 0, left, h)
  defp lift(tree, {@empty, right}, h), do: descend(tree, 1, right, h)

  defp descend(tree, side, delta, h) do
    pair = children(tree)
    sibling = elem(pair, 1 - side)
    local = cover(tree)

    if sibling == @empty do
      rebuild(local, side, add_fresh(elem(pair, side), delta, h), sibling)
    else
      share(local, side, elem(pair, side), sibling, delta, h)
    end
  end

  defp share(local, side, child, sibling, delta, h) do
    case lift(child, delta, h) do
      {:lift, rest, single} ->
        case take_height(cover(sibling), h) do
          :missing ->
            rebuild(local, side, add_cover(rest, single), sibling)

          residual ->
            parent = rebuild(local, side, rest, replace_cover(sibling, residual))
            {:lift, parent, single}
        end

      updated ->
        rebuild(local, side, updated, sibling)
    end
  end

  defp rebuild(@empty, side, {:columns, _, _, _} = child, other),
    do: {:columns, side, other, child}

  defp rebuild(local, 0, child, other), do: node(local, child, other)
  defp rebuild(local, 1, child, other), do: node(local, other, child)
  defp add_cover({base, _} = leaf, single) when is_integer(base), do: combine(leaf, single)

  # Incremental lifting can cross the same threshold as decoding.
  # Redistribute the small shared cover only along a spine of proven
  # prefix siblings. A band contributes no local coverage of its own.
  defp add_cover({{_, runs} = old, l, r} = tree, single)
       when tuple_size(runs) == @column_runs - 1 do
    local = combine(old, single)

    if is_tuple(elem(local, 1)) and tuple_size(elem(local, 1)) == @column_runs do
      promote(l, r, local) || replace_cover(tree, local)
    else
      replace_cover(tree, local)
    end
  end

  defp add_cover(tree, single), do: replace_cover(tree, combine(cover(tree), single))

  defp promote({p, _} = leaf, t, local) when is_integer(p) and p > 0,
    do: promote(t, leaf, local, 1)

  defp promote(t, {p, _} = leaf, local) when is_integer(p) and p > 0,
    do: promote(t, leaf, local, 0)

  defp promote(_, _, _), do: nil

  defp promote(t, leaf, local, side) do
    with {_, []} = sibling <- combine(local, leaf),
         {:columns, _, _, _} = pair <- column_child(t, sibling, side, local) do
      pair
    else
      _ -> nil
    end
  end

  defp column_child({0, _} = tip, sibling, side, local),
    do: columns(combine(local, tip), sibling, side)

  defp column_child({:band, _, _, {l, r}}, sibling, side, local) do
    if child = promote(l, r, local), do: {:columns, side, sibling, child}
  end

  defp column_child(_, _, _, _), do: nil

  defp take_height({h, runs}, h), do: {h - 1, runs}
  defp take_height({base, runs}, h) when h < base, do: put_run({h - 1, runs}, {h + 1, base})
  defp take_height({_, []}, _), do: :missing
  defp take_height({_, [_]} = leaf, h), do: take_interior(leaf, h)

  defp take_height({base, runs} = leaf, h) do
    block = tail_block(runs)
    index = tuple_size(block) - 1
    last = elem(block, index)

    cond do
      high(last) < h ->
        :missing

      high(last) > h ->
        take_interior(leaf, h)

      low(last) < h ->
        {base, replace_tail(runs, put_elem(block, index, compact({low(last), h - 1})))}

      true ->
        drop_run(leaf, low(last))
    end
  end

  defp take_interior(leaf, h) do
    case next_run(leaf, h) do
      {a, b} when a <= h ->
        leaf |> drop_run(a) |> put_run({a, h - 1}) |> put_run({h + 1, b})

      _ ->
        :missing
    end
  end

  defp drop_run({base, [_]}, _), do: {base, []}

  defp drop_run({base, t}, h) do
    case Blocks.delete(t, h) do
      {x} -> {base, [pair(x)]}
      t -> {base, t}
    end
  end

  defp put_run(leaf, {lo, hi}) when lo > hi, do: leaf
  defp put_run({_, t}, {1, hi}), do: {hi, t}
  defp put_run({base, []}, run), do: {base, [run]}
  defp put_run({base, [x]}, run), do: put_run({base, {compact(x)}}, run)
  defp put_run({base, t}, run), do: {base, Blocks.put(t, compact(run))}

  defp next_run({_, []}, _), do: nil
  defp next_run({_, [{_, b} = run]}, h), do: if(b >= h, do: run)

  defp next_run({_, blocks}, h) do
    t = Blocks.select(blocks, h)
    i = first(t, h, 0, tuple_size(t))
    if i < tuple_size(t), do: pair(elem(t, i))
  end

  # Disjoint additions from a verified receipt chain have the same
  # precondition as issuance. General replay still uses union/2.
  def extend(old, delta) do
    case single_height(delta) do
      nil -> union(old, delta)
      height -> add_fresh(old, delta, height)
    end
  end

  # The same private value can cross an image boundary in disjoint or
  # column form. Compare full effective intervals at the common refinement.
  # A matching inherited label cancels because descendants exclude it.
  def equivalent?(a, b), do: equivalent?(a, b, @empty, @empty)

  defp equivalent?({x, _} = a, {y, _} = b, u, v) when is_integer(x) and is_integer(y),
    do: combine(u, a) === combine(v, b)

  defp equivalent?(a, b, u, v) do
    left = combine(u, label(a))
    right = combine(v, label(b))
    {x, y} = children(a)
    {r, s} = children(b)
    {left, right} = if left === right, do: {@empty, @empty}, else: {left, right}
    equivalent?(x, r, left, right) and equivalent?(y, s, left, right)
  end

  def union(@empty, b), do: b
  def union(a, @empty), do: a
  def union(a, a), do: a
  def union({x, _} = a, {y, _} = b) when is_integer(x) and is_integer(y), do: combine(a, b)

  def union({:columns, _, _, _} = a, {p, _} = b) when is_integer(p), do: overlay(a, b)
  def union({p, _} = a, {:columns, _, _, _} = b) when is_integer(p), do: overlay(b, a)
  def union({:columns, _, _, _} = a, b), do: merge(a, b, nil, nil)
  def union(a, {:columns, _, _, _} = b), do: merge(a, b, nil, nil)

  def union({n, _} = a, b) when is_integer(n), do: add_root(b, a)
  def union(a, {n, _} = b) when is_integer(n), do: add_root(a, b)

  def union(a, b) do
    cond do
      h = single_height(b) -> insert_one(a, b, h)
      h = single_height(a) -> insert_one(b, a, h)
      true -> merge(a, b, nil, nil)
    end
  end

  # A single-cell replay is redundant only if the *whole* cell is
  # covered. A partially covered target still needs descendant masking.
  defp add_root(tree, delta) do
    case layer(children(tree)) do
      {:layer, level, _, _} ->
        root = combine(cover(tree), delta)
        if member?(delta, level), do: root, else: replace_cover(tree, root)

      {:band, lo, hi, _} ->
        if overlaps?(delta, lo, hi),
          do: merge(tree, delta, nil, nil),
          else: add_cover(tree, delta)

      _ ->
        case single_height(delta) do
          nil -> merge(tree, delta, nil, nil)
          h -> insert_cell(tree, delta, h)
        end
    end
  end

  defp insert_one(tree, delta, h), do: insert_cell(tree, delta, h)

  defp insert_cell(tree, delta, h) do
    case coverage(tree, delta, h) do
      :full -> tree
      :empty -> add_fresh(tree, delta, h)
      :partial -> merge(tree, delta, nil, nil)
    end
  end

  defp coverage(tree, {:layer, _, _, _} = delta, h), do: coverage(tree, children(delta), h)

  defp coverage(tree, delta, h) do
    cond do
      member?(cover(tree), h) ->
        :full

      is_integer(elem(tree, 0)) ->
        :empty

      is_integer(elem(delta, 0)) ->
        :partial

      true ->
        side = if elem(delta, 0) == @empty, do: 1, else: 0
        coverage(elem(children(tree), side), elem(delta, side), h)
    end
  end

  # Normalization has already removed local ancestry. At each node only
  # the opposite path can mask a residual. The path is persistent, so the
  # two children share the exact same ancestor index.
  defp merge(@empty, b, nil, _), do: b
  defp merge(a, @empty, _, nil), do: a

  defp merge({x, _} = a, {y, _} = b, pa, pb) when is_integer(x) and is_integer(y),
    do: combine(exclude(a, pb), exclude(b, pa))

  defp merge(a, b, pa, pb) do
    x = label(a)
    y = label(b)
    local = combine(exclude(x, pb), exclude(y, pa))
    {l, r} = children(a)
    {s, t} = children(b)
    {pa, pb} = if x == y, do: {pa, pb}, else: {merge_inherit(pa, x), merge_inherit(pb, y)}
    left = merge(l, s, pa, pb)
    right = merge(r, t, pa, pb)
    normalize_merge(local, left, right, a, b)
  end

  defp label({:columns, _, _, _}), do: @empty
  defp label(t), do: cover(t)

  # Unlike wire validation, a merge subtracts the whole ancestor union.
  # Coalesce it once per path, including third and subsequent labels.
  defp merge_inherit(parent, @empty), do: parent
  defp merge_inherit(nil, label), do: {label, nil}
  defp merge_inherit({cover, nil}, label), do: {combine(cover, label), nil}

  # Before this merge the sibling covers on each side were disjoint.
  # Any height newly shared by both children must occur somewhere in
  # each input. A small input therefore bounds the search for a lift.
  defp normalize_merge(@empty, {:columns, _, _, _} = l, r, _, _), do: expanded_branch(l, r)
  defp normalize_merge(@empty, l, {:columns, _, _, _} = r, _, _), do: expanded_branch(l, r)
  defp normalize_merge(@empty, {p, _} = l, r, _, _) when is_integer(p), do: expanded_branch(l, r)
  defp normalize_merge(@empty, l, {p, _} = r, _, _) when is_integer(p), do: expanded_branch(l, r)

  defp normalize_merge(local, l, r, a, b) do
    x = cover(l)
    y = cover(r)

    if is_map(elem(x, 1)) and is_map(elem(y, 1)) do
      budget = div(min(run_count(x), run_count(y)), @bulk_ratio)

      case support(b, budget) || support(a, budget) do
        nil -> branch(local, l, r)
        mask -> factor(local, l, r, intersection(intersection(mask, x), y))
      end
    else
      branch(local, l, r)
    end
  end

  # This mask only limits the search. Never treat it as evidence of
  # full spatial coverage. Charge for all visited nodes and ranges.
  defp support(tree, budget) do
    case collect_support(tree, {budget, []}) do
      nil -> nil
      {_, []} -> @empty
      {_, [range]} -> pack([range])
      {_, ranges} -> pack(coalesce(Enum.sort(ranges), [], 1, 0, []))
    end
  end

  defp collect_support(_, nil), do: nil

  defp collect_support({:band, _, _, pair}, state), do: collect_support(pair, state)

  defp collect_support({:columns, _, _, _} = t, state),
    do: collect_support(open_columns(t), state)

  defp collect_support({:layer, h, _, _}, {budget, acc}) when budget > 0,
    do: {budget - 1, [{h, h} | acc]}

  defp collect_support(@empty, state), do: state
  defp collect_support(_, {remaining, _}) when remaining <= 0, do: nil

  defp collect_support({base, _} = leaf, {budget, acc}) when is_integer(base) do
    left = budget - run_count(leaf) - 1
    if left >= 0, do: {left, intervals(leaf) ++ acc}
  end

  defp collect_support({l, r}, {budget, acc}),
    do: collect_support(r, collect_support(l, {budget - 1, acc}))

  defp collect_support({cover, l, r}, state),
    do: collect_support({l, r}, collect_support(cover, state))

  # Keep the widest ancestor in its original searchable form. When
  # replacing it, charge the smaller label to the new, wider one.
  def inherit(index, @empty), do: index
  def inherit(nil, local), do: {local, nil}

  def inherit({root, other}, local) do
    {root, insert} =
      if run_count(local) > run_count(root), do: {local, root}, else: {root, local}

    more =
      Enum.reduce(intervals(insert), other || :gb_trees.empty(), fn {lo, hi}, acc ->
        :gb_trees.insert(hi, lo, acc)
      end)

    {root, more}
  end

  def intersects?(nil, _, _), do: false
  def intersects?({root, nil}, lo, hi), do: overlaps?(root, lo, hi)

  def intersects?({root, more}, lo, hi) do
    overlaps?(root, lo, hi) or
      case :gb_trees.next(:gb_trees.iterator_from(lo, more)) do
        {_, start, _} -> start <= hi
        :none -> false
      end
  end

  defp exclude(@empty, _), do: @empty
  defp exclude(local, nil), do: local
  defp exclude(local, {root, nil}), do: subtract(local, root)

  # With at most two edges, direct lookup is cheaper than building a
  # per-point cache. This test itself visits at most seven nodes.
  def shallow?(region), do: shallow?(region, 2)
  defp shallow?({n, _}, _) when is_integer(n), do: true
  defp shallow?(_, 0), do: false

  defp shallow?(tree, depth) do
    {l, r} = children(tree)
    shallow?(l, depth - 1) and shallow?(r, depth - 1)
  end

  # Batch-local traversal. Remember the inherited index at visited
  # forks. The leaf already has its own index and needs no conversion.
  def path(tree, point), do: path(tree, point, nil)
  defp path({:band, _, _, pair}, point, index), do: path(pair, point, index)
  defp path({:columns, _, _, _} = t, point, index), do: path(open_columns(t), point, index)

  defp path({:layer, h, l, r} = tree, point, index) do
    leaf = if in_cells?({l, r}, point), do: restore_layer(1, h), else: @empty
    {{index, leaf}, tree}
  end

  defp path({base, _} = leaf, _, index) when is_integer(base), do: {{index, leaf}, leaf}

  defp path({local, l, r}, point, index),
    do: path({:indexed, inherit(index, local), l, r}, point, nil)

  defp path({:indexed, index, l, r}, point, _) do
    {hit, {left, right}} = path({l, r}, point, index)
    {hit, {:indexed, index, left, right}}
  end

  defp path(pair, point, index) do
    {side, rest} = Tree.next(point)
    {hit, next} = path(elem(pair, side), rest, index)
    {hit, put_elem(pair, side, next)}
  end

  def on_path?({index, leaf}, h), do: member?(leaf, h) or intersects?(index, h, h)

  def combine(@empty, b), do: b
  def combine(a, @empty), do: a
  def combine(a, a), do: a
  def combine({a, []}, {b, []}), do: {max(a, b), []}

  def combine({base, %{last: finish} = t}, {0, [{lo, hi}]}) when lo > finish do
    if lo == finish + 1,
      do: {base, Blocks.extend(t, hi)},
      else: {base, Blocks.put(t, compact({lo, hi}))}
  end

  def combine({_, %{n: n}} = x, {0, [{lo, hi}]} = y) when lo < hi,
    do: edit_or_merge(x, y, n)

  def combine({base, t} = x, {0, [{lo, hi} = run]}) when not is_list(t) do
    last = tail_block(t)
    index = tuple_size(last) - 1
    last_run = elem(last, index)
    finish = high(last_run)

    cond do
      lo > finish + 1 ->
        {base, append(t, last, compact(run))}

      lo == finish + 1 ->
        extended = put_elem(last, index, {low(last_run), hi})
        {base, replace_tail(t, extended)}

      true ->
        add_interval(x, lo, hi)
    end
  end

  def combine({0, [_]} = x, {_, t} = y) when not is_list(t), do: combine(y, x)

  def combine({p, []} = x, {base, %{n: n}} = y) when p > base and p > 1,
    do: edit_or_merge(y, x, n)

  def combine({base, %{n: n}} = x, {p, []} = y) when p > base and p > 1,
    do: edit_or_merge(x, y, n)

  def combine({a, []}, {_, t} = b) when not is_list(t), do: add_interval(b, 1, a)
  def combine({_, t} = a, {b, []}) when not is_list(t), do: add_interval(a, 1, b)

  def combine({base, x} = a, {base, y} = b) when is_map(x) and is_map(y) do
    cond do
      x.n <= y.n and Blocks.extends?(x, y) -> b
      y.n <= x.n and Blocks.extends?(y, x) -> a
      true -> by_size(a, b)
    end
  end

  def combine({_, x} = a, {_, y} = b) when is_map(x) or is_map(y), do: by_size(a, b)
  def combine(a, b), do: bulk(a, b)

  # Small deliveries should not repack every old run. Price indexed
  # edits relative to both inputs, including runs swallowed by bridges.
  defp by_size(a, b) do
    x = run_count(a)
    y = run_count(b)

    cond do
      @bulk_ratio * x <= y -> edit_or_merge(b, a, y)
      @bulk_ratio * y <= x -> edit_or_merge(a, b, x)
      true -> bulk(a, b)
    end
  end

  defp edit_or_merge(large, small, size) do
    edit(large, small, size, &add_interval/3) || bulk(large, small)
  end

  # Price touched paths against the current directory. Consuming even a few
  # runs can copy many paths when endpoints are geometrically spaced.
  defp edit(large, small, size, operation),
    do: edits(intervals(small), large, size, operation)

  defp edits([], leaf, _, _), do: leaf
  defp edits(_, _, budget, _) when budget <= 0, do: nil

  # A word-sized endpoint bounds trie depth. A unit addition can bridge
  # at most two neighbors. Avoid a second search in these ordinary batches.
  defp edits([{h, h} | rest], {_, %{last: last}} = leaf, budget, operation)
       when last <= 0xFFFF_FFFF_FFFF_FFFF,
       do: edits(rest, operation.(leaf, h, h), budget - @bulk_ratio, operation)

  defp edits([{lo, hi} | rest], {_, blocks} = leaf, budget, operation) do
    left = price(blocks, lo - 1, hi + 1, 1, budget)
    if left >= 0, do: edits(rest, operation.(leaf, lo, hi), left, operation)
  end

  defp price(_, _, _, _, budget) when budget <= 0, do: -1
  defp price(t, _, _, depth, budget) when is_list(t), do: budget - depth

  defp price(t, lo, hi, depth, budget) when is_tuple(t) do
    start = first(t, lo, 0, tuple_size(t))
    stop = first(t, hi + 1, start, tuple_size(t))
    budget - depth * (1 + stop - start)
  end

  defp price(%{left: l, right: r, pivot: pivot}, lo, hi, depth, budget) do
    cond do
      Blocks.high(l) < lo ->
        price(r, lo, hi, depth + 1, budget)

      hi < pivot ->
        price(l, lo, hi, depth + 1, budget)

      true ->
        left = price(l, lo, hi, depth + 1, budget)
        price(r, lo, hi, depth + 1, left)
    end
  end

  # Consume only intersecting or adjacent runs. The first gap ends the edit.
  defp add_interval({base, _} = leaf, _, hi) when hi <= base, do: leaf
  defp add_interval({base, _} = leaf, lo, hi) when lo <= base + 1, do: bridge(leaf, 1, hi)

  defp add_interval(leaf, lo, hi) do
    case next_run(leaf, lo - 1) do
      {a, b} when a <= lo and hi <= b -> leaf
      _ -> bridge(leaf, lo, hi)
    end
  end

  defp bridge(leaf, lo, hi) do
    case next_run(leaf, lo - 1) do
      {a, b} when a <= hi + 1 -> bridge(drop_run(leaf, a), min(lo, a), max(hi, b))
      _ -> put_run(leaf, {lo, hi})
    end
  end

  defp replace_tail(t, last) when is_tuple(t), do: last
  defp replace_tail(blocks, last), do: Blocks.put(blocks, elem(last, tuple_size(last) - 1))

  defp tail_block(t) when is_tuple(t), do: t
  defp tail_block(blocks), do: Blocks.tail(blocks)

  defp append(t, _, run) when is_tuple(t) and tuple_size(t) < @block,
    do: Tuple.insert_at(t, tuple_size(t), run)

  defp append(t, _, run), do: Blocks.put(t, run)

  defp bulk({a, _} = x, {b, _} = y) do
    coalesce(runs(x), runs(y), 1, max(a, b), []) |> pack()
  end

  # Keep the open interval in registers. Only completed runs need tuples.
  defp coalesce([], [], lo, hi, acc), do: Enum.reverse([{lo, hi} | acc])

  defp coalesce([{a, _} | _] = xs, [{b, _} | _] = ys, lo, hi, acc) when b < a,
    do: coalesce(ys, xs, lo, hi, acc)

  defp coalesce([], ys, lo, hi, acc), do: coalesce(ys, [], lo, hi, acc)

  defp coalesce([{a, b} | xs], ys, lo, hi, acc) when a <= hi + 1,
    do: coalesce(xs, ys, lo, max(hi, b), acc)

  defp coalesce([{a, b} | xs], ys, lo, hi, acc), do: coalesce(xs, ys, a, b, [{lo, hi} | acc])

  # Expanded v2 leaves have no inherited cover. A prefix containing the
  # opposite cover lifts it intact, leaving only gaps on the prefix side.
  def expanded_branch({a, []} = l, {b, []} = r) when is_integer(a) and is_integer(b),
    do: branch(@empty, l, r)

  # An edit can split a former prefix sibling. Keep both complete
  # children relative to the outside cover even when neither is a leaf.
  def expanded_branch({:columns, _, _, _} = l, r), do: {:columns, 0, r, l}
  def expanded_branch(l, {:columns, _, _, _} = r), do: {:columns, 1, l, r}
  def expanded_branch({p, t} = l, r) when is_integer(p) and is_list(t), do: columns(r, l, 1)
  def expanded_branch(l, {p, t} = r) when is_integer(p) and is_list(t), do: columns(l, r, 0)
  def expanded_branch({p, _} = l, r) when is_integer(p), do: columns(l, r, 0)
  def expanded_branch(l, {p, _} = r) when is_integer(p), do: columns(r, l, 1)
  def expanded_branch(l, r), do: branch(@empty, l, r)

  defp lift_prefix(tree, p, side) do
    {base, runs} = local = cover(tree)

    if not is_list(runs) and p >= Blocks.high(runs) do
      {first, gaps} = Blocks.prepend(runs, {p, []}, &prefix_gaps/3)

      sibling =
        if base == 0,
          do: from_entries(first, gaps),
          else: from_entries(0, [gap(base + 1, first) | gaps])

      rebuild(local, side, replace_cover(tree, @empty), sibling)
    else
      if side == 0, do: branch(@empty, tree, {p, []}), else: branch(@empty, {p, []}, tree)
    end
  end

  # Walk runs in descending order. Each lower endpoint bounds the next gap.
  defp prefix_gaps(t, n, {hi, acc}), do: prefix_gaps(t, n, hi, acc)
  defp prefix_gaps(_, 0, hi, acc), do: {hi, acc}

  defp prefix_gaps(t, n, hi, acc) do
    run = elem(t, n - 1)
    last = high(run)
    rest = if last < hi, do: [gap(last + 1, hi) | acc], else: acc
    prefix_gaps(t, n - 1, low(run) - 1, rest)
  end

  @compile {:inline, gap: 2}
  defp gap(h, h), do: h
  defp gap(lo, hi), do: {lo, hi}

  # Only immediate covers can be common to the two complete subtrees.
  def branch(local, @empty, @empty), do: local
  def branch(local, @empty, r), do: node(local, @empty, r)
  def branch(local, l, @empty), do: node(local, l, @empty)

  def branch(local, l, r), do: factor(local, l, r, intersection(cover(l), cover(r)))
  defp factor(local, l, r, @empty), do: node(local, l, r)

  defp factor(local, l, r, common) do
    left = replace_cover(l, subtract(cover(l), common))
    right = replace_cover(r, subtract(cover(r), common))
    node(combine(local, common), left, right)
  end

  def common?({a, _}, {b, _}) when a > 0 and b > 0, do: true
  def common?(@empty, _), do: false
  def common?(_, @empty), do: false
  def common?(a, b), do: not only_prefix?(a, b)

  def only_prefix?(a, b), do: is_nil(first_overlap(a, b))

  # Find the first shared height after the common prefix. Check the
  # longer prefix against the opposite residual before walking both tails.
  def first_overlap({m, x} = a, {n, y} = b) do
    left = indexed_runs(x)
    right = indexed_runs(y)
    r = run_count(a)
    s = run_count(b)

    cond do
      r > 0 and low(at(left, 0)) <= n -> low(at(left, 0))
      s > 0 and low(at(right, 0)) <= m -> low(at(right, 0))
      true -> first_overlap(left, 0, r, right, 0, s)
    end
  end

  defp indexed_runs(list) when is_list(list), do: List.to_tuple(list)
  defp indexed_runs(t), do: t

  defp first_overlap(a, 0, n, b, 0, m) when (is_map(a) or is_map(b)) and n > 0 and m > 0 do
    [x | left] = Blocks.chunks(a, [])
    [y | right] = Blocks.chunks(b, [])
    scan(x, 0, left, y, 0, right)
  end

  defp first_overlap(_, i, i, _, _, _), do: nil
  defp first_overlap(_, _, _, _, j, j), do: nil

  defp first_overlap(a, i, r, b, j, s) do
    x = at(a, i)
    y = at(b, j)

    cond do
      high(x) < low(y) -> first_overlap(a, i + 1, r, b, j, s)
      high(y) < low(x) -> first_overlap(a, i, r, b, j + 1, s)
      true -> max(low(x), low(y))
    end
  end

  defp scan(a, i, [], _, _, _) when i == tuple_size(a), do: nil
  defp scan(_, _, _, b, j, []) when j == tuple_size(b), do: nil
  defp scan(a, i, [x | xs], b, j, ys) when i == tuple_size(a), do: scan(x, 0, xs, b, j, ys)
  defp scan(a, i, xs, b, j, [y | ys]) when j == tuple_size(b), do: scan(a, i, xs, y, 0, ys)

  defp scan(a, i, xs, b, j, ys) do
    x = elem(a, i)
    y = elem(b, j)

    cond do
      high(x) < low(y) -> scan(a, i + 1, xs, b, j, ys)
      high(y) < low(x) -> scan(a, i, xs, b, j + 1, ys)
      true -> max(low(x), low(y))
    end
  end

  def intersection(@empty, _), do: @empty
  def intersection(_, @empty), do: @empty
  def intersection(a, a), do: a
  def intersection({n, []}, {m, []}), do: {min(n, m), []}
  def intersection({n, []}, b), do: through(b, n)
  def intersection(a, {n, []}), do: through(a, n)
  def intersection({0, [{lo, hi}]}, b), do: clip(b, lo, hi)
  def intersection(a, {0, [{lo, hi}]}), do: clip(a, lo, hi)

  def intersection({_, x} = a, {_, y} = b) when is_map(x) or is_map(y) do
    cond do
      @bulk_ratio * run_count(a) <= run_count(b) -> intersect_ranges(a, b)
      @bulk_ratio * run_count(b) <= run_count(a) -> intersect_ranges(b, a)
      true -> pack(overlap(intervals(a), intervals(b)))
    end
  end

  def intersection(a, b), do: pack(overlap(intervals(a), intervals(b)))

  defp intersect_ranges(small, large), do: pack(walk(intervals(small), large, :keep))

  # Merge sorted disjoint source ranges with the other cover. The stack
  # holds a current tuple and untouched right subtrees. Skip a subtree
  # only by its actual last endpoint or a lower bound on its first run.
  # A run can cross a directory partition.
  defp walk(ranges, {0, blocks}, mode), do: sweep(ranges, [blocks], 0, mode, [])

  defp walk(ranges, {base, blocks}, mode),
    do: sweep(ranges, [{{1, base}}, blocks], 0, mode, [])

  defp sweep([], _, _, _, acc), do: Enum.reverse(acc)
  defp sweep(rest, [], _, :drop, acc), do: Enum.reverse(acc, rest)
  defp sweep(_, [], _, :keep, acc), do: Enum.reverse(acc)

  defp sweep([{lo, hi} = run | tail] = source, [node | rest] = stack, _, mode, acc)
       when is_map(node) do
    cond do
      node.last < lo -> sweep(source, rest, 0, mode, acc)
      node.lo > hi -> sweep(tail, stack, 0, mode, unmatched(run, mode, acc))
      true -> sweep(source, [node.left, node.right | rest], 0, mode, acc)
    end
  end

  defp sweep(source, [t | rest], i, mode, acc) when i == tuple_size(t),
    do: sweep(source, rest, 0, mode, acc)

  defp sweep([{lo, hi} = run | tail] = source, [t | _] = stack, i, mode, acc) do
    {a, b} = pair(elem(t, i))

    cond do
      b < lo ->
        sweep(source, stack, i + 1, mode, acc)

      a > hi ->
        sweep(tail, stack, i, mode, unmatched(run, mode, acc))

      true ->
        output = matched(mode, lo, hi, a, b, acc)

        if b < hi,
          do: sweep([{b + 1, hi} | tail], stack, i + 1, mode, output),
          else: sweep(tail, stack, i, mode, output)
    end
  end

  defp unmatched(run, :drop, acc), do: [run | acc]
  defp unmatched(_, :keep, acc), do: acc

  defp matched(:keep, lo, hi, a, b, acc), do: [{max(lo, a), min(hi, b)} | acc]
  defp matched(:drop, lo, _, a, _, acc) when lo < a, do: [{lo, a - 1} | acc]
  defp matched(:drop, _, _, _, _, acc), do: acc

  defp through({_, t} = a, n) do
    if Blocks.high(indexed_runs(t)) <= n, do: a, else: clip(a, 1, n)
  end

  defp clip({_, blocks} = a, lo, hi) when is_map(blocks),
    do: pack(walk([{lo, hi}], a, :keep))

  defp clip(a, lo, hi) do
    if overlaps?(a, lo, hi) do
      result = if lo <= elem(a, 0), do: [{lo, min(elem(a, 0), hi)}], else: []
      pack(clip(a, lo, hi, result))
    else
      @empty
    end
  end

  defp clip(a, lo, hi, acc) do
    case next_run(a, lo) do
      {x, y} when x <= hi -> clip(a, y + 1, hi, [{max(lo, x), min(hi, y)} | acc])
      _ -> Enum.reverse(acc)
    end
  end

  defp overlap([], _), do: []
  defp overlap(_, []), do: []

  defp overlap([{a, b} | xs] = x, [{c, d} | ys] = y) do
    rest = if b <= d, do: overlap(xs, y), else: overlap(x, ys)
    if b < c or d < a, do: rest, else: [{max(a, c), min(b, d)} | rest]
  end

  defp subtract(@empty, _), do: @empty
  defp subtract(a, a), do: @empty

  defp subtract(a, {0, [{h, h}]}) do
    case take_height(a, h) do
      :missing -> a
      leaf -> leaf
    end
  end

  defp subtract({n, _} = a, {b, []}) when n >= b do
    if n == b, do: {0, elem(a, 1)}, else: put_run({0, elem(a, 1)}, {b + 1, n})
  end

  defp subtract({0, [{lo, hi}]} = a, b) do
    if overlaps?(b, lo, hi), do: pack(cut(lo, hi, b)), else: a
  end

  defp subtract({_, blocks} = a, b) when is_map(blocks) do
    n = run_count(a)
    budget = div(n, @bulk_ratio)

    if run_count(b) <= budget do
      edit(a, b, n, &erase/3) || subtract_all(a, b)
    else
      subtract_all(a, b)
    end
  end

  defp subtract(a, b), do: subtract_all(a, b)

  defp subtract_all(a, b), do: pack(residuals(a, b))

  defp residuals(a, {_, blocks} = b) when is_map(blocks),
    do: walk(intervals(a), b, :drop)

  defp residuals(a, b),
    do: Enum.flat_map(intervals(a), fn {lo, hi} -> cut(lo, hi, b) end)

  defp erase({base, t}, lo, hi) when lo <= base do
    if hi < base, do: put_run({lo - 1, t}, {hi + 1, base}), else: erase({lo - 1, t}, lo, hi)
  end

  defp erase(leaf, lo, hi) do
    case next_run(leaf, lo) do
      {a, b} when a <= hi ->
        rest = leaf |> drop_run(a) |> put_run({a, lo - 1})
        if b > hi, do: put_run(rest, {hi + 1, b}), else: erase(rest, lo, hi)

      _ ->
        leaf
    end
  end

  def overlaps?({base, _}, lo, _hi) when lo <= base, do: true
  def overlaps?({_, []}, _, _), do: false
  def overlaps?({_, [{a, b}]}, lo, hi), do: a <= hi and b >= lo

  def overlaps?({_, blocks}, lo, hi) when is_map(blocks),
    do: overlaps?({0, Blocks.select(blocks, lo)}, lo, hi)

  def overlaps?({_, t}, lo, hi) do
    i = first(t, lo, 0, tuple_size(t))
    i < tuple_size(t) and low(elem(t, i)) <= hi
  end

  def run_count({_, blocks}) when is_map(blocks),
    do: Blocks.count(blocks)

  def run_count({_, t}) when is_tuple(t), do: tuple_size(t)
  def run_count({_, l}), do: length(l)

  defp cut(lo, hi, {_, blocks} = b) when is_map(blocks),
    do: walk([{lo, hi}], b, :drop)

  defp cut(lo, hi, {base, runs}) do
    rest = indexed_runs(runs)
    start = max(lo, base + 1)
    size = if is_tuple(rest), do: tuple_size(rest), else: run_count({base, rest})
    remove(start, hi, rest, first(rest, start, 0, size), size)
  end

  # Seek past unrelated ancestor intervals instead of copying them into
  # every descendant. Only actual overlaps can split a residual interval.
  defp at(runs, i) when is_tuple(runs), do: elem(runs, i)
  defp at(blocks, i), do: Blocks.at(blocks, i)

  defp first(_, _, i, i), do: i

  defp first(t, h, l, r) do
    mid = div(l + r, 2)
    if high(at(t, mid)) < h, do: first(t, h, mid + 1, r), else: first(t, h, l, mid)
  end

  defp remove(lo, hi, _, _, _) when lo > hi, do: []
  defp remove(lo, hi, _, i, i), do: [{lo, hi}]

  defp remove(lo, hi, runs, i, size) do
    {a, b} = pair(at(runs, i))

    cond do
      a > hi -> [{lo, hi}]
      a > lo -> [{lo, a - 1} | remove(b + 1, hi, runs, i + 1, size)]
      true -> remove(b + 1, hi, runs, i + 1, size)
    end
  end
end
