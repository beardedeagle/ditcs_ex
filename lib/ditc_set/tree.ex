defmodule DITCSet.Tree do
  @moduledoc false

  import Bitwise
  @type id :: 0 | 1 | {id(), id()} | {:cell, non_neg_integer(), pos_integer()}
  @type t ::
          non_neg_integer()
          | {non_neg_integer(), t(), t()}
          | {:focus, bitstring(), bitstring(), t(), non_neg_integer()}

  def identity({:cell, _, _} = id), do: id
  def identity({l, r}), do: branch(identity(l), identity(r))
  def identity(n), do: n

  defp branch(0, 0), do: 0
  defp branch(1, 1), do: 1
  defp branch(l, r), do: {l, r}

  def split(0), do: {0, 0}
  def split(1), do: {{1, 0}, {0, 1}}

  # A single deep cell needs just its heap index with a leading sentinel.
  # Branching identities still use the normalized tree.
  @short 16
  def split({:cell, n, index}), do: divide(n, index)
  def split(id), do: partition(id, 0, [])

  defp partition(1, n, rev) when n >= @short do
    size = n + 1
    <<index::size(^size)>> = :erlang.list_to_bitstring([<<1::1>> | Enum.reverse(rev)])
    divide(n, index)
  end

  defp partition({0, r}, n, rev), do: partition(r, n + 1, [<<1::1>> | rev])
  defp partition({l, 0}, n, rev), do: partition(l, n + 1, [<<0::1>> | rev])
  defp partition(1, _, rev), do: {wrap({1, 0}, rev), wrap({0, 1}, rev)}
  defp partition({l, r}, _, rev), do: {wrap({l, 0}, rev), wrap({0, r}, rev)}

  defp divide(n, index), do: {{:cell, n + 1, index * 2}, {:cell, n + 1, index * 2 + 1}}
  defp wrap(t, []), do: t
  defp wrap(t, [<<0::1>> | rest]), do: wrap({t, 0}, rest)
  defp wrap(t, [<<1::1>> | rest]), do: wrap({0, t}, rest)
  def expand({:cell, n, index}), do: unpack(<<index::size(n)>>)
  def expand(id), do: id
  defp unpack(<<>>), do: 1
  defp unpack(<<0::1, t::bitstring>>), do: {unpack(t), 0}
  defp unpack(<<1::1, t::bitstring>>), do: {0, unpack(t)}

  def unite({:cell, n, a}, {:cell, n, b}) when bxor(a, b) == 1 do
    parent = {:cell, n - 1, a >>> 1}
    if n == @short + 1, do: {:ok, expand(parent)}, else: {:ok, parent}
  end

  def unite({:cell, _, _} = a, b), do: unite(expand(a), expand(b))
  def unite(a, {:cell, _, _} = b), do: unite(a, expand(b))

  def unite(0, x), do: {:ok, x}
  def unite(x, 0), do: {:ok, x}

  def unite({a, b}, {c, d}) do
    with {:ok, l} <- unite(a, c), {:ok, r} <- unite(b, d), do: {:ok, branch(l, r)}
  end

  def unite(_, _), do: {:error, :overlap}

  def owns?(n, _) when is_integer(n), do: n == 1

  def owns?({:cell, n, index}, bits) do
    path = <<index::size(n)>>

    case bits do
      <<^path::bitstring-size(^n), _::bitstring>> -> true
      _ when bit_size(bits) < n -> path == <<bits::bitstring, 0::size(n - bit_size(bits))>>
      _ -> false
    end
  end

  def owns?(pair, bits) do
    {side, rest} = next(bits)
    owns?(elem(pair, side), rest)
  end

  def next(<<>>), do: {0, <<>>}
  def next(<<bit::1, rest::bitstring>>), do: {bit, rest}

  # After a pure event a single owned cell is uniform and at least as
  # high as its sibling's minimum. Until ownership or history changes,
  # fill is a no-op and the only possible growth is in this cell.
  def focus({:cell, depth, index}, tree, height) do
    path = <<index::size(depth)>>
    {:focus, path, endpoint(path), tree, height}
  end

  def focus(_, tree, _), do: tree

  def materialize({:focus, path, _, base, h}), do: replace(base, path, h)
  def materialize(tree), do: tree

  defp replace(_, <<>>, h), do: h

  defp replace(tree, <<side::1, rest::bitstring>>, h) do
    {l, r} = halves(tree)
    if side == 0, do: node(replace(l, rest, h), r), else: node(l, replace(r, rest, h))
  end

  def height({:focus, path, _, tree, h}, bits) do
    n = bit_size(path)

    if match?(<<^path::bitstring-size(^n), _::bitstring>>, bits) or
         (bit_size(bits) < n and path == <<bits::bitstring, 0::size(n - bit_size(bits))>>),
       do: h,
       else: height(tree, bits)
  end

  def height(n, _) when is_integer(n), do: n

  def height({n, _, _} = tree, bits) do
    {side, rest} = next(bits)
    n + height(elem(tree, side + 1), rest)
  end

  def normalize({n, l, r}), do: shift(node(normalize(l), normalize(r)), n)
  def normalize(n), do: n

  defp minimum({n, _, _}), do: n
  defp minimum(n), do: n
  defp maximum({n, l, r}), do: n + max(maximum(l), maximum(r))
  defp maximum(n), do: n
  defp shift(t, 0), do: t
  defp shift({n, l, r}, d), do: {n + d, l, r}
  defp shift(n, d), do: n + d

  # Expose absolute child heights on descent, factor the common base on ascent.
  def halves({n, l, r}), do: {shift(l, n), shift(r, n)}
  def halves(n), do: {n, n}
  defp node(n, r) when is_integer(n) and n === r, do: n

  defp node(l, r) do
    n = min(minimum(l), minimum(r))
    {n, shift(l, -n), shift(r, -n)}
  end

  # Bound structural comparisons on paths with a bottom-only difference.
  def merge(a, a), do: materialize(a)
  def merge({:focus, _, _, _, _} = a, b), do: merge(materialize(a), b)
  def merge(a, {:focus, _, _, _, _} = b), do: merge(a, materialize(b))
  def merge(a, b), do: merge(a, b, 2)
  defp merge(0, b, _), do: b
  defp merge(a, 0, _), do: a
  defp merge(a, b, _) when is_integer(a) and is_integer(b), do: max(a, b)

  defp merge(a, b, n) do
    {l, r} = halves(a)
    {s, t} = halves(b)
    # Save equality probes for real branches. An unchanged scalar
    # sibling needs no traversal even below a long unary prefix.
    cond do
      is_integer(r) and r === t -> node(merge(l, s, n), r)
      is_integer(l) and l === s -> node(l, merge(r, t, n))
      true -> node(merged(l, s, n), merged(r, t, n))
    end
  end

  # Structural inequality is already decided at this node. No need
  # to spend the budget on an equality check before recursing.
  defguardp mismatch(root1, l1, r1, root2, l2, r2)
            when root1 != root2 or (is_integer(l1) and is_integer(l2) and l1 != l2) or
                   (is_integer(r1) and is_integer(r2) and r1 != r2)

  defp merged({h, l, r} = a, {k, s, t} = b, n) when n > 0 and mismatch(h, l, r, k, s, t),
    do: merge(a, b, n)

  defp merged(a, b, n) when n > 0 and a === b, do: a
  defp merged(a, b, n), do: merge(a, b, n - 1)

  def leq?(a, a), do: true
  def leq?(a, b), do: ordered?(materialize(a), materialize(b), 2)
  defp ordered?(a, b, _) when is_integer(a), do: a <= minimum(b)
  defp ordered?(a, b, _) when is_integer(b), do: maximum(a) <= b

  defp ordered?(a, b, n) do
    {l, r} = halves(a)
    {s, t} = halves(b)

    cond do
      is_integer(r) and r === t -> ordered?(l, s, n)
      is_integer(l) and l === s -> ordered?(r, t, n)
      true -> child_ordered?(l, s, n) and child_ordered?(r, t, n)
    end
  end

  defp child_ordered?({h, l, r} = a, {k, s, t} = b, n) when n > 0 and mismatch(h, l, r, k, s, t),
    do: ordered?(a, b, n)

  defp child_ordered?(a, b, n) when n > 0 and a === b, do: true
  defp child_ordered?(a, b, n), do: ordered?(a, b, n - 1)

  def step(id, tree) do
    case fill(id, tree) do
      ^tree -> elem(grow(id, tree), 1)
      changed -> changed
    end
  end

  defp fill(id, t) when id == 0 or is_integer(t), do: t
  defp fill(1, t), do: maximum(t)

  defp fill({a, b}, t) do
    {l, r} = halves(t)
    x = fill(a, l)
    y = fill(b, r)

    cond do
      a == 1 -> node(max(x, minimum(y)), y)
      b == 1 -> node(x, max(y, minimum(x)))
      true -> node(x, y)
    end
  end

  defp grow(1, n) when is_integer(n), do: {{0, 0}, n + 1}

  defp grow({a, b}, tree) do
    {l, r} = halves(tree)
    left = if a != 0, do: grow(a, l)
    right = if b != 0, do: grow(b, r)

    {{expansions, descents}, result} =
      if is_nil(right) or (left != nil and elem(left, 0) < elem(right, 0)) do
        {cost, new} = left
        {cost, node(new, r)}
      else
        {cost, new} = right
        {cost, node(l, new)}
      end

    extra = if is_integer(tree), do: 1, else: 0
    {{expansions + extra, descents + 1}, result}
  end

  def diff(before, later, id \\ 1), do: diff(before, later, id, [], [])
  defp diff(_, _, 0, _, acc), do: acc
  defp diff(a, b, _, _, acc) when is_integer(a) and a === b, do: acc

  defp diff(a, b, _, rev, acc) when is_integer(a) and is_integer(b) and a < b,
    do: [{path(rev), a + 1, b} | acc]

  defp diff(a, b, id, rev, acc) do
    {left, right} = if id == 1, do: {1, 1}, else: id
    {l, r} = halves(a)
    {s, t} = halves(b)
    acc = diff(r, t, right, [<<1::1>> | rev], acc)
    diff(l, s, left, [<<0::1>> | rev], acc)
  end

  # Exact writes and voids only consume the first changed cell.
  def witness(before, later, id), do: first(before, later, id, [])
  defp first(_, _, 0, _), do: nil
  defp first(a, b, _, _) when is_integer(a) and a === b, do: nil
  defp first(a, b, _, rev) when is_integer(a) and is_integer(b) and a < b, do: {path(rev), b}

  defp first(a, b, id, rev) do
    {left, right} = if id == 1, do: {1, 1}, else: id
    {l, r} = halves(a)
    {s, t} = halves(b)
    first(l, s, left, [<<0::1>> | rev]) || first(r, t, right, [<<1::1>> | rev])
  end

  defp path([]), do: <<>>
  defp path(rev), do: :erlang.list_to_bitstring(:lists.reverse(rev))

  def point?(<<>>), do: true

  def point?(bits) do
    n = bit_size(bits) - 1
    match?(<<_::bitstring-size(^n), 1::1>>, bits)
  end

  def endpoint(<<>>), do: <<>>

  def endpoint(path) do
    n = bit_size(path) - 1

    case path do
      <<prefix::bitstring-size(^n), 0::1>> -> endpoint(prefix)
      _ -> path
    end
  end
end
