defmodule DITCSet.FragmentedTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Clock, Codec}

  @pairs 257

  setup do
    {:ok, writer} = Clock.seed("history")
    {:ok, empty} = DITCSet.new("history", "key", "1")
    %{writer: writer, empty: empty}
  end

  # The unsplit root issues consecutive integer heights. Expected membership
  # and live bindings can therefore be computed without a library lookup.
  defp dot(height), do: {"history", <<>>, height}
  defp value(height), do: <<height::16>>
  defp bindings(heights), do: Map.new(heights, &{dot(&1), value(&1)})
  defp live(record), do: elem(DITCSet.get(record), 0)

  defp merge(record, delta) do
    {:ok, merged} = DITCSet.sync(record, delta)
    merged
  end

  defp detached(token) do
    scope = DITCSet.scope(token)
    {:ok, bytes} = Codec.encode(token)
    {:ok, decoded} = Codec.decode(bytes, scope, :token, fn ^bytes, ^scope, :token -> :ok end)
    decoded
  end

  defp mode(:reverse_mixed, pair) when rem(pair, 2) == 0, do: :exact
  defp mode(:mixed, pair) when rem(pair, 2) == 1, do: :exact
  defp mode(_, _), do: :sparse

  defp append_pairs(writer, empty, layout) do
    Enum.reduce(1..@pairs, {writer, empty, [], []}, fn pair, {owner, local, late, reads} ->
      height = 2 * pair

      {:ok, next, _, packet} =
        DITCSet.put(owner, empty, DITCSet.blind(empty), value(height - 1), :sparse)

      {:ok, final, updated, _} =
        DITCSet.put(next, local, DITCSet.context(local), value(height), mode(layout, pair))

      assert live(updated) == bindings([height])

      reads =
        if pair in [31, 32, 33, 128, 256, @pairs],
          do: [{height, DITCSet.context(updated)} | reads],
          else: reads

      {final, updated, [packet | late], reads}
    end)
  end

  for layout <- [:sparse, :mixed, :reverse_mixed] do
    test "#{layout} replacements preserve every delayed blind write", %{
      writer: writer,
      empty: empty
    } do
      {owner, partial, late, reads} = append_pairs(writer, empty, unquote(layout))
      last = 2 * @pairs
      {:ok, _, _, future} = DITCSet.put(owner, empty, DITCSet.blind(empty), value(last + 1))
      filled = Enum.reduce(late, partial, &merge(&2, &1))
      odds = Enum.to_list(1..last//2)
      assert live(filled) == bindings([last | odds])
      for height <- 1..last, do: assert(DITCSet.contains?(filled, dot(height)))
      refute DITCSet.contains?(filled, dot(last + 1))

      for {cutoff, saved} <- reads, token <- [saved, detached(saved)], height <- 1..(last + 1) do
        expected = height <= cutoff and rem(height, 2) == 0
        assert DITCSet.contains?(token, dot(height)) == expected
      end

      {:ok, cleared, removal} = DITCSet.clear(filled, detached(DITCSet.context(partial)))
      assert live(cleared) == bindings(odds)
      reordered = Enum.reduce(Enum.reverse(late), removal, &merge(&2, &1))
      replayed = reordered |> merge(partial) |> merge(future) |> merge(filled)
      assert live(replayed) == bindings([last + 1 | odds])
      for height <- 1..(last + 1), do: assert(DITCSet.contains?(replayed, dot(height)))
    end
  end

  test "each side removes one binding still live on its peer", %{writer: writer, empty: empty} do
    blind = DITCSet.blind(empty)

    {packets, _} =
      Enum.map_reduce(1..1024, writer, fn height, owner ->
        {:ok, next, _, packet} = DITCSet.put(owner, empty, blind, value(height))
        {packet, next}
      end)

    [shared, second, third | rest] = packets
    common = shared |> merge(second) |> merge(third)
    left = Enum.reduce(Enum.take_every(rest, 2), common, &merge(&2, &1))
    right = Enum.reduce(Enum.take_every(tl(rest), 2), merge(second, third), &merge(&2, &1))
    {:ok, left, _} = DITCSet.clear(left, DITCSet.context(second))
    {:ok, right_base, _} = DITCSet.clear(right, DITCSet.context(third))
    right = merge(right_base, shared)
    expected = bindings([1 | Enum.to_list(4..1024)])

    for merged <- [merge(left, right), merge(right, left)] do
      assert live(merged) == expected
      assert DITCSet.contains?(merged, dot(2))
      assert DITCSet.contains?(merged, dot(3))
      assert live(merge(merged, common)) == expected
    end

    # Deliberate negative control. Two tentative writes from one predecessor
    # can propose different values for the same dot. Never commit both.
    {:ok, _, _, conflicting} = DITCSet.put(writer, empty, blind, "different")
    other = merge(right_base, conflicting)
    assert {:error, :binding_conflict} = DITCSet.sync(left, other)
    assert {:error, :binding_conflict} = DITCSet.sync(other, left)
  end

  test "a long gapped dyadic cell has canonical bulk, reverse and prefix-collapse forms", %{
    writer: writer,
    empty: empty
  } do
    {:ok, owner, _} = Clock.fork(writer)
    blind = DITCSet.blind(empty)

    {deltas, _} =
      Enum.map_reduce(1..1058, owner, fn h, w ->
        {:ok, next, _, d} = DITCSet.put(w, empty, blind, value(h), :sparse)
        assert live(d) == bindings([h])
        {d, next}
      end)

    {odds, evens} =
      Enum.split_with(deltas, fn d ->
        [{_, _, n}] = Map.keys(live(d))
        rem(n, 2) == 1
      end)

    even = Enum.reduce(evens, empty, &merge/2)
    assert even == Enum.reduce(Enum.reverse(evens), empty, &merge/2)
    token = detached(DITCSet.context(even))
    assert token == DITCSet.context(even)
    filled = Enum.reduce(odds, even, &merge/2)
    assert filled == merge(even, Enum.reduce(odds, &merge/2))
    assert live(filled) == bindings(1..1058)

    for h <- 1..1058 do
      assert DITCSet.contains?(token, dot(h)) == (rem(h, 2) == 0)
      refute DITCSet.contains?(filled, {"history", <<1::1>>, h})
    end

    assert filled.history.region == {{1058, []}, {0, []}}
  end

  test "overlapping exact and promoted histories prune only covered dots", %{
    writer: writer,
    empty: empty
  } do
    {pairs, _} =
      Enum.map_reduce(1..530, writer, fn i, w ->
        {:ok, next, _, a} = DITCSet.put(w, empty, DITCSet.blind(empty), value(i), :exact)
        {:ok, ^next, _, b} = DITCSet.put(w, empty, DITCSet.blind(empty), value(i), :sparse)
        {{a, b}, next}
      end)

    exact = Enum.reduce(pairs, empty, fn {a, _}, acc -> merge(a, acc) end)

    even =
      pairs
      |> tl()
      |> Enum.take_every(2)
      |> Enum.reduce(empty, fn {_, b}, acc -> merge(b, acc) end)

    mixed = merge(exact, even)
    assert mixed == merge(even, exact)
    assert mixed.history.cloud == MapSet.new(1..530//2, &dot/1)
    assert live(mixed) == bindings(1..530)
    assert detached(DITCSet.context(mixed)) == DITCSet.context(mixed)
  end

  for layout <- [:exact, :sparse, :mixed] do
    test "#{layout} asymmetric clears survive decode, overlap and replay across the shortcut boundary",
         %{writer: writer, empty: empty} do
      {packets, _} =
        Enum.map_reduce(1..167, writer, fn i, w ->
          mode =
            case unquote(layout) do
              :mixed -> mode(:mixed, i)
              other -> other
            end

          {:ok, next, _, d} = DITCSet.put(w, empty, DITCSet.blind(empty), value(i), mode)
          {d, next}
        end)

      all = Enum.reduce(packets, &merge/2)
      small = Enum.reduce(Enum.take(packets, 33), &merge/2)

      for n <- [0, 1, 2, 4, 5, 31, 32, 33, 166, 167] do
        obs = Enum.reduce(Enum.take(packets, n), empty, &merge/2)
        {:ok, left, delta} = DITCSet.clear(all, DITCSet.context(obs))
        scope = DITCSet.scope(left)
        {:ok, bytes} = Codec.encode(left)

        assert {:ok, ^left} =
                 Codec.decode(bytes, scope, :record, fn ^bytes, ^scope, :record -> :ok end)

        expected = bindings((n + 1)..167//1)

        for right <- [all, small, delta] do
          assert live(merge(left, right)) == expected
          assert live(merge(right, left)) == expected
          assert merge(merge(left, right), all) == left
        end
      end
    end
  end

  test "adjacent ranges preserve both endpoints, old reads and delayed writes", %{
    writer: w,
    empty: empty
  } do
    {deltas, _} = issue(w, empty, 520, :sparse)

    for n <- [127, 128, 129, 255, 256, 257] do
      h = 2 * n
      original = view(deltas, 2..h//2)
      token = detached(DITCSet.context(original))
      tail = view(deltas, (h + 1)..(h + 5))
      expected = bindings(Enum.to_list(2..h//2) ++ Enum.to_list((h + 1)..(h + 5)))

      for result <- [merge(original, tail), merge(tail, original)] do
        assert live(result) == expected
        assert DITCSet.contains?(result, dot(h + 5))
        assert DITCSet.contains?(result, dot(h))
        refute DITCSet.contains?(token, dot(h + 1))
        assert detached(DITCSet.context(result)) == DITCSet.context(result)
        full = merge(result, deltas[h - 1])
        {:ok, cleared, _} = DITCSet.clear(full, token)

        assert live(merge(cleared, original)) ==
                 bindings([h - 1 | Enum.to_list((h + 1)..(h + 5))])
      end
    end
  end

  test "one interior run changes a detached PUT and clear", %{writer: w, empty: empty} do
    {deltas, writer} = issue(w, empty, 1028, :sparse)
    common = view(deltas, List.delete(Enum.to_list(4..1028//4), 516))
    local = merge(common, deltas[516])
    peer = merge(common, deltas[517])
    token = detached(DITCSet.context(peer))
    {:ok, _, next, delta} = DITCSet.put(writer, local, token, value(1029), :sparse)
    assert live(next) == bindings([516, 1029])
    assert next == merge(local, delta)
    {:ok, left, _} = DITCSet.clear(local, DITCSet.context(deltas[516]))
    {:ok, right, _} = DITCSet.clear(peer, DITCSet.context(deltas[517]))
    assert live(left) == live(right)
    {:ok, cleared, _} = DITCSet.clear(left, detached(DITCSet.context(right)))
    assert live(merge(merge(cleared, local), peer)) == %{}
  end

  test "opposing removals cross both cutoffs without losing shared or concurrent writes", %{
    writer: w,
    empty: empty
  } do
    for layout <- [:exact, :sparse, :mixed] do
      {deltas, _} = issue(w, empty, 260, layout)
      a = view(deltas, 1..129)
      b = merge(view(deltas, 131..258), deltas[1])

      for {i, j} <- [{4, 5}, {8, 9}, {15, 16}, {16, 17}, {31, 32}, {32, 33}, {64, 65}, {128, 128}] do
        {:ok, left, _} = DITCSet.clear(a, DITCSet.context(view(deltas, 131..(130 + j))))
        {:ok, right, _} = DITCSet.clear(b, DITCSet.context(view(deltas, 2..(1 + i))))

        expected =
          bindings([1 | Enum.to_list((i + 2)..129//1) ++ Enum.to_list((131 + j)..258//1)])

        for result <- [merge(left, right), merge(right, left)] do
          assert live(result) == expected
          assert live(merge(merge(result, a), b)) == expected

          for h <- 1..260,
              do: assert(DITCSet.contains?(result, dot(h)) == (h <= 258 and h != 130))
        end
      end
    end
  end

  test "the removal index and the bulk filter agree across density changes", %{
    writer: w,
    empty: e
  } do
    {ds, _} = issue(w, e, 1024, :exact)
    a = view(ds, 1..512)
    b = view(ds, 513..1024)

    for n <- [170, 171, 192, 193, 255, 256, 257, 307, 308] do
      {:ok, left, _} = DITCSet.clear(a, DITCSet.context(view(ds, 1..n)))
      {:ok, right, _} = DITCSet.clear(b, DITCSet.context(view(ds, 513..(512 + n))))
      expected = bindings(Enum.to_list((n + 1)..512) ++ Enum.to_list((513 + n)..1024))

      for count <- [1, n] do
        l = merge(left, view(ds, 513..(512 + count)))
        r = merge(right, view(ds, 1..count))

        for result <- [merge(l, r), merge(r, l)] do
          assert live(result) == expected
          assert live(merge(result, merge(a, b))) == expected
          for h <- 1..1024, do: assert(DITCSet.contains?(result, dot(h)))
        end
      end
    end
  end

  test "a mixed extension preserves holes and checks clouds past the last shared run", %{
    writer: w,
    empty: e
  } do
    {ds, _} = issue(w, e, 1024, :mixed)
    {exact, _} = issue(w, e, 1024, :exact)
    {:ok, _, _, changed} = DITCSet.put(w, e, DITCSet.blind(e), "changed", :exact)

    for last <- [510, 512, 1024] do
      left = view(ds, 1..(last - 1))
      right = merge(view(ds, 1..(last - 2)), ds[last])
      {:ok, a, _} = DITCSet.clear(left, DITCSet.context(view(ds, 3..(last - 3)//2)))
      {:ok, b, _} = DITCSet.clear(right, DITCSet.context(view(ds, 4..(last - 2)//2)))

      # The same write can arrive as a singleton context or a sparse range.
      {:ok, removed, _} = DITCSet.clear(a, DITCSet.context(exact[last]))
      {:ok, without, _} = DITCSet.clear(b, DITCSet.context(ds[last]))
      seen = merge(a, exact[last])
      expected = bindings([1, 2, last - 1, last])

      for {x, y, values} <- [
            {a, b, expected},
            {removed, b, Map.delete(expected, dot(last))},
            {seen, without, Map.delete(expected, dot(last))}
          ] do
        result = merge(x, y)
        assert merge(y, x) == result
        assert live(result) == values
        assert detached(DITCSet.context(result)) == DITCSet.context(view(ds, 1..last))
        assert merge(result, view(ds, 1..last)) == result
      end

      bad = merge(view(ds, 2..(last - 1)), changed)
      assert {:error, :binding_conflict} = DITCSet.sync(bad, b)
      assert {:error, :binding_conflict} = DITCSet.sync(b, bad)
    end
  end

  test "equal histories intersect live domains and reject conflicting common bindings", %{
    writer: w,
    empty: empty
  } do
    for mode <- [:exact, :sparse] do
      {deltas, _} = issue(w, empty, 120, mode)
      all = view(deltas, 1..120)
      {:ok, a, _} = DITCSet.clear(all, DITCSet.context(view(deltas, 2..50)))
      {:ok, b, _} = DITCSet.clear(all, DITCSet.context(view(deltas, 51..119)))
      assert live(merge(a, b)) == bindings([1, 120])
      {:ok, _, _, conflict} = DITCSet.put(w, empty, DITCSet.blind(empty), "changed", mode)
      bad = merge(view(deltas, 2..120), conflict)
      assert {:error, :binding_conflict} = DITCSet.sync(a, bad)
      assert {:error, :binding_conflict} = DITCSet.sync(bad, a)
    end
  end

  test "one fill extends a fragmented right cell by seven heights", %{writer: w, empty: empty} do
    {:ok, l, r} = Clock.fork(w)

    for count <- [127, 128, 129, 255, 256, 257] do
      h = 2 * count
      {deltas, r} = issue(r, empty, h, :sparse)
      record = view(deltas, 2..h//2)
      {_, l} = issue(l, empty, h + 7, :sparse)
      {:ok, both} = Clock.join(l, r)

      {:ok, _, next, _} =
        DITCSet.put(both, record, detached(DITCSet.context(record)), "fill", :sparse)

      high = {"history", <<1::1>>, h + 7}
      assert live(next) == %{high => "fill"}
      refute DITCSet.contains?(record, high)
      assert DITCSet.contains?(next, high)
      assert detached(DITCSet.context(next)) == DITCSet.context(next)

      for i <- 1..h do
        assert DITCSet.contains?(next, {"history", <<1::1>>, i}) == (rem(i, 2) == 0)
        refute DITCSet.contains?(next, dot(i))
      end
    end
  end

  defp issue(w, empty, count, layout) do
    {packets, next} =
      Enum.map_reduce(1..count, w, fn h, owner ->
        mode = if layout == :mixed, do: mode(layout, h), else: layout
        {:ok, next, _, d} = DITCSet.put(owner, empty, DITCSet.blind(empty), value(h), mode)
        {{h, d}, next}
      end)

    {Map.new(packets), next}
  end

  defp view(deltas, heights),
    do: heights |> Enum.map(&Map.fetch!(deltas, &1)) |> Enum.reduce(&merge/2)

  test "an incomplete or false removal index cannot change a one-sided survivor", %{
    writer: w,
    empty: empty
  } do
    {deltas, _} = issue(w, empty, 30, :exact)
    all = view(deltas, 1..29)
    {:ok, partial, _} = DITCSet.clear(all, DITCSet.context(view(deltas, 1..3)))
    other = view(deltas, [1, 2, 3, 30])
    expected = bindings(4..30)

    for ids <- [[1, 2], [1, 2, 2], [1, 2, 4], [1, 2, 30], [3, 2, 1]] do
      stale = %{partial | removed: Enum.map(ids, &dot/1)}

      for merged <- [merge(stale, other), merge(other, stale)] do
        assert live(merged) == expected
        assert merged.removed == Enum.map(1..3, &dot/1)
      end
    end
  end

  test "missing or stale removal metadata cannot suppress a concurrent dot", %{
    writer: writer,
    empty: empty
  } do
    {:ok, w, a, _} = DITCSet.put(writer, empty, DITCSet.blind(empty), "a")
    {:ok, _, b, _} = DITCSet.put(w, empty, DITCSet.blind(empty), "b")
    full = merge(a, b)
    {:ok, partial, _} = DITCSet.clear(full, DITCSet.context(a))

    for hint <- [nil, [], [dot(2)], [dot(3)]] do
      record = Map.put(partial, :removed, hint)
      assert merge(record, full) == partial
      assert live(merge(record, full)) == live(b)
      assert live(merge(full, record)) == live(b)
    end
  end
end
