defmodule DITCSet.Blocks do
  @moduledoc false
  import Bitwise
  # Canonical compressed binary trie on the lower endpoints. A leaf fits
  # in one tuple. Splitting by rank would move all later entries on prepend.
  @size 128
  @type t ::
          tuple()
          | %{
              n: pos_integer(),
              lo: non_neg_integer(),
              pivot: pos_integer(),
              hi: pos_integer(),
              left: t(),
              right: t(),
              last: pos_integer()
            }
  @compile {:inline, count: 1, high: 1, key: 1}

  def count(t) when is_tuple(t), do: tuple_size(t)
  def count(t), do: t.n
  def tail(t) when is_tuple(t), do: t
  def tail(t), do: tail(t.right)

  def high(t) when is_map(t), do: t.last

  def high(t) do
    case elem(t, tuple_size(t) - 1) do
      {_, b} -> b
      n -> n
    end
  end

  # Compare equal, shared left subtrees once and only follow the right
  # spine. A split leaf or a changed partition takes the general path.
  def extends?(%{pivot: p, left: l, right: a}, %{pivot: p, left: l, right: b}),
    do: extends?(a, b)

  def extends?(a, b) when is_tuple(a) and is_tuple(b) and tuple_size(a) <= tuple_size(b) do
    n = tuple_size(a) - 1
    prefix?(a, b, n) and key(elem(a, n)) == key(elem(b, n)) and high(a) <= endpoint(elem(b, n))
  end

  def extends?(_, _), do: false

  defp endpoint({_, h}), do: h
  defp endpoint(h), do: h
  defp prefix?(_, _, 0), do: true
  defp prefix?(a, b, n), do: elem(a, n - 1) == elem(b, n - 1) and prefix?(a, b, n - 1)

  defp key({a, _}), do: a
  defp key(h), do: h

  def from_list(entries) do
    t = List.to_tuple(entries)
    split(t, 0, tuple_size(t))
  end

  defp split(t, i, n) when n <= @size, do: slice(t, i, n)

  defp split(t, i, n) do
    a = key(elem(t, i))
    b = key(elem(t, i + n - 1))
    {lo, mid, hi} = bounds(a, b)
    j = partition(t, mid, i, i + n, 1)
    branch(lo, mid, hi, split(t, i, j - i), split(t, j, i + n - j))
  end

  # Search from both ends. A one-run partition needs constant probes
  # even on a long spine of exponentially spaced lower endpoints.
  defp partition(t, pivot, lo, hi, stride) do
    cond do
      lo + 2 * stride >= hi -> locate(t, pivot, lo, hi)
      key(elem(t, hi - stride - 1)) < pivot -> locate(t, pivot, hi - stride, hi - 1)
      key(elem(t, lo + stride)) >= pivot -> locate(t, pivot, lo + 1, lo + stride)
      true -> partition(t, pivot, lo, hi, 2 * stride)
    end
  end

  defp slice(t, 0, n) when n == tuple_size(t), do: t
  defp slice(t, i, n), do: List.to_tuple(copy(t, i, i + n, []))
  defp copy(_, i, i, acc), do: acc
  defp copy(t, i, j, acc), do: copy(t, i, j - 1, [elem(t, j - 1) | acc])

  defp bounds(a, b) do
    <<top, rest::binary>> = :binary.encode_unsigned(bxor(a, b))
    half = 1 <<< (byte_size(rest) * 8 + msb(top))
    lo = band(a, -2 * half)
    {lo, lo + half, lo + 2 * half}
  end

  defp msb(n) when n < 2, do: 0
  defp msb(n), do: 1 + msb(n >>> 1)

  defp branch(lo, mid, hi, l, r),
    do: %{lo: lo, pivot: mid, hi: hi, n: count(l) + count(r), left: l, right: r, last: high(r)}

  defp locate(_, _, i, i), do: i

  defp locate(t, h, l, r) do
    mid = div(l + r, 2)
    if key(elem(t, mid)) < h, do: locate(t, h, mid + 1, r), else: locate(t, h, l, mid)
  end

  def chunks(t, rest) when is_tuple(t), do: [t | rest]
  def chunks(%{left: l, right: r}, rest), do: chunks(l, chunks(r, rest))

  def at(t, i) when is_tuple(t), do: elem(t, i)

  def at(%{left: l, right: r}, i) do
    n = count(l)
    if i < n, do: at(l, i), else: at(r, i - n)
  end

  # A run can cross a partition. Search by the actual last high endpoint.
  def select(t, _) when is_tuple(t), do: t

  def select(%{left: l, right: r}, h) do
    if high(l) < h, do: select(r, h), else: select(l, h)
  end

  def prepend(t, acc, fun) when is_tuple(t), do: fun.(t, tuple_size(t), acc)
  def prepend(%{left: l, right: r}, acc, fun), do: prepend(l, prepend(r, acc, fun), fun)

  def extend(%{right: r} = t, h), do: %{t | last: h, right: extend(r, h)}

  def extend(t, h) do
    j = tuple_size(t) - 1
    put_elem(t, j, {key(elem(t, j)), h})
  end

  def put(t, entry), do: insert(t, key(entry), entry)

  defp insert(t, h, e) when is_tuple(t) do
    i =
      if tuple_size(t) > 0 and key(elem(t, tuple_size(t) - 1)) < h,
        do: tuple_size(t),
        else: locate(t, h, 0, tuple_size(t))

    if i < tuple_size(t) and key(elem(t, i)) == h do
      put_elem(t, i, e)
    else
      split(Tuple.insert_at(t, i, e), 0, tuple_size(t) + 1)
    end
  end

  defp insert(%{lo: lo, hi: hi} = t, h, e) when h < lo or h >= hi do
    {a, b, c} = bounds(lo, h)
    if h < lo, do: branch(a, b, c, {e}, t), else: branch(a, b, c, t, {e})
  end

  defp insert(%{pivot: mid, left: l} = t, h, e) when h < mid do
    new = insert(l, h, e)
    %{t | left: new, n: t.n + count(new) - count(l)}
  end

  defp insert(%{right: r} = t, h, e) do
    new = insert(r, h, e)
    %{t | right: new, n: t.n + count(new) - count(r), last: high(new)}
  end

  def delete(t, h) when is_tuple(t), do: Tuple.delete_at(t, locate(t, h, 0, tuple_size(t)))

  def delete(%{pivot: mid, left: l, right: r} = t, h) do
    if h < mid, do: shrink(t, delete(l, h), r), else: shrink(t, l, delete(r, h))
  end

  defp shrink(_, {}, r), do: r
  defp shrink(_, l, {}), do: l

  defp shrink(%{n: n}, l, r) when n <= @size + 1,
    do: List.to_tuple(Tuple.to_list(l) ++ Tuple.to_list(r))

  defp shrink(t, l, r), do: %{t | n: t.n - 1, left: l, right: r, last: high(r)}
end
