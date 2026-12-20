defmodule DITCSet.ForkHistoryTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Clock, Codec, Region}

  @scope {"n", "k", "1"}
  @empty {0, []}

  test "a known root and partially shared sibling heights avoid quadratic work" do
    for shape <- [:early, :late, :partial, :separate, :same] do
      small = run(shape, 512)
      large = run(shape, 1024)
      assert large < 3 * small, "work for #{shape} grew from #{small} to #{large}"
    end
  end

  defp run(shape, size) do
    {:ok, seed} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "1")
    {:ok, writer, root, _} = DITCSet.put(seed, empty, DITCSet.blind(empty), "root", :sparse)
    {:ok, l, r} = Clock.fork(writer)
    initial = if shape == :late, do: empty, else: root
    {:reductions, before} = Process.info(self(), :reductions)

    {record, l, r} =
      Enum.reduce(2..(size + 1), {initial, l, r}, fn h, {s, l, r} ->
        {l, s} = write(l, s, empty, seen?(shape, 0, h))
        {r, s} = write(r, s, empty, seen?(shape, 1, h))
        {s, l, r}
      end)

    {:reductions, after_run} = Process.info(self(), :reductions)
    token = DITCSet.context(record)
    {:ok, bytes} = Codec.encode(token)

    assert {:ok, ^token} =
             Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)

    for {side, x, w} <- [{0, <<>>, l}, {1, <<1::1>>, r}] do
      for h <- 2..(size + 1) do
        assert DITCSet.contains?(token, {"n", x, h}) == seen?(shape, side, h)
      end

      {:ok, _, future, _} = Clock.event(w)
      refute DITCSet.contains?(token, future)
    end

    {:ok, full} = DITCSet.sync(root, record)
    {:ok, cleared, _} = DITCSet.clear(full, token)
    assert cleared.live == if(shape == :late, do: root.live, else: %{})
    assert {:ok, ^cleared} = DITCSet.sync(cleared, record)
    after_run - before
  end

  defp seen?(:partial, 0, h), do: rem(h - 2, 4) < 2
  defp seen?(:separate, 1, h), do: rem(h, 2) == 1
  defp seen?(shape, 1, _) when shape in [:early, :late], do: false
  defp seen?(_, _, h), do: rem(h, 2) == 0

  defp write(owner, s, empty, seen) do
    r = if seen, do: s, else: empty
    {:ok, next, updated, _} = DITCSet.put(owner, r, DITCSet.context(r), "x", :sparse)
    {next, if(seen, do: updated, else: s)}
  end

  test "a fresh height lifts exactly the common part, preserving canonical blocks and gaps" do
    for n <- [1, 2, 3, 127, 128, 129, 130, 256, 257, 385], width <- [0, 2], side <- [0, 1] do
      sibling = Region.leaf(2, for(i <- 1..n, do: {5 * i, 5 * i + width}))
      tree = put_elem({@empty, @empty}, 1 - side, sibling)

      for h <- [1, 2, 5, 6, 5 * n, 5 * n + width, 5 * n + 3] do
        delta = Region.insert(@empty, <<side::1>>, h, h)
        assert Region.add_fresh(tree, delta, h) == Region.union(tree, delta)
        lifted = Region.add_fresh(tree, delta, h)
        expected = h <= 2 or Enum.any?(1..n, fn i -> h in (5 * i)..(5 * i + width) end)
        assert Region.member?(Region.cover(lifted), h) == expected
      end
    end
  end

  test "a copied writer is rejected inside and at the end of an indexed sparse leaf" do
    {:ok, seed} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "1")
    {:ok, l, _} = Clock.fork(seed)

    {writers, {future, record}} =
      Enum.map_reduce(1..257, {l, empty}, fn _, {owner, current} ->
        {:ok, gap, _, _} = Clock.event(owner)

        {:ok, next, updated, _} =
          DITCSet.put(gap, current, DITCSet.context(current), "v", :sparse)

        {gap, {next, updated}}
      end)

    for i <- [0, 127, 128, 256] do
      old = Enum.at(writers, i)
      assert {:error, :not_fresh} = DITCSet.put(old, record, DITCSet.blind(empty), "x")
      assert {:error, :not_fresh} = DITCSet.put(old, empty, DITCSet.context(record), "x")
    end

    assert {:ok, _, _, _} = DITCSet.put(future, record, DITCSet.context(record), "x")
  end

  test "only a proven prefix permits skipping opposite residual lookups" do
    for n <- [1, 127, 128, 129, 257], shared <- [true, false] do
      a = Region.leaf(3, for(i <- 1..n, do: {6 * i, 6 * i + 1}))
      b = Region.leaf(4, for(i <- 1..n, do: {6 * i + 3, 6 * i + 4}))
      other = if shared, do: Region.combine(b, Region.leaf(0, [{6 * n + 1, 6 * n + 2}])), else: b
      expected = if shared, do: 6 * n + 1
      assert Region.first_overlap(a, other) == expected
      assert Region.first_overlap(other, a) == expected
      assert Region.first_overlap(a, {6, []}) == 6
      assert Region.only_prefix?(a, other) == not shared
      assert Region.only_prefix?(other, a) == not shared
      refute Region.only_prefix?(a, {6, []})
      refute Region.only_prefix?({6, []}, a)
    end
  end

  test "one extra write survives real opposing clears with unequal cloud or region" do
    for layout <- [:exact, :sparse, :odd, :even] do
      {:ok, seed} = Clock.seed("n")
      {:ok, empty} = DITCSet.new("n", "k", "1")

      {writes, _} =
        Enum.map_reduce(1..1025, seed, fn h, w ->
          odd = rem(h, 2) == 1
          exact = layout == :exact or (layout == :odd and odd) or (layout == :even and not odd)
          mode = if exact, do: :exact, else: :sparse
          {:ok, next, _, d} = DITCSet.put(w, empty, DITCSet.blind(empty), <<h::16>>, mode)
          {d, next}
        end)

      {main, [extra]} = Enum.split(writes, 1024)
      a = Enum.take_every(main, 2)
      b = Enum.take_every(tl(main), 2)

      for n <- [256, 511, 512] do
        left = merge(opposing(a, b, n), extra)
        right = opposing(b, a, n)
        expected = Map.new((2 * n + 1)..1025, fn h -> {{"n", <<>>, h}, <<h::16>>} end)

        for result <- [merge(left, right), merge(right, left)] do
          assert result.live == expected
          for h <- 1..1025, do: assert(DITCSet.contains?(result, {"n", <<>>, h}))
          refute DITCSet.contains?(result, {"n", <<>>, 1026})
          assert merge(result, left) == result
        end
      end
    end
  end

  test "shared tail and mixed overlap still remove accounted writes and reject conflicts" do
    {:ok, seed} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "1")
    blind = DITCSet.blind(empty)

    for mode <- [:exact, :sparse] do
      {packets, last} =
        Enum.map_reduce(1..260, seed, fn i, w ->
          layout = if rem(i, 2) == 0, do: :sparse, else: mode
          {:ok, next, _, d} = DITCSet.put(w, empty, blind, "v", layout)
          {d, next}
        end)

      odds = packets |> Enum.take_every(2) |> Enum.reduce(&merge/2)
      evens = packets |> tl() |> Enum.take_every(2) |> Enum.reduce(&merge/2)
      {:ok, _, _, left_tail} = DITCSet.put(last, empty, blind, "same", mode)
      {:ok, _, _, right_tail} = DITCSet.put(last, empty, blind, "same", :sparse)
      {:ok, _, _, conflict} = DITCSet.put(last, empty, blind, "bad", :sparse)
      {:ok, _, delete} = DITCSet.clear(empty, DITCSet.context(right_tail))
      left = merge(odds, left_tail)

      for {right, size} <- [{merge(evens, delete), 260}, {merge(evens, right_tail), 261}] do
        result = merge(left, right)
        assert merge(right, left) == result
        assert map_size(result.live) == size
        assert DITCSet.contains?(result, {"n", <<>>, 261})
        assert Map.has_key?(result.live, {"n", <<>>, 261}) == (size == 261)
      end

      bad = merge(evens, conflict)
      assert {:error, :binding_conflict} = DITCSet.sync(left, bad)
      assert {:error, :binding_conflict} = DITCSet.sync(bad, left)
    end
  end

  test "common live conflicts still fail when only a prefix is shared" do
    {:ok, seed} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "1")
    {:ok, w, left, _} = DITCSet.put(seed, empty, DITCSet.blind(empty), "x", :sparse)
    {:ok, _, bad, _} = DITCSet.put(seed, empty, DITCSet.blind(empty), "y", :sparse)
    {:ok, _, right, _} = DITCSet.put(w, bad, DITCSet.blind(empty), "z", :sparse)
    assert {:error, :binding_conflict} = DITCSet.sync(left, right)
    assert {:error, :binding_conflict} = DITCSet.sync(right, left)
  end

  defp opposing(home, away, n) do
    all = Enum.reduce(home, &merge/2)
    consumed = Enum.reduce(Enum.take(home, n), &merge/2)
    {:ok, partial, _} = DITCSet.clear(all, DITCSet.context(consumed))
    merge(partial, Enum.reduce(Enum.take(away, n), &merge/2))
  end

  defp merge(a, b) do
    {:ok, s} = DITCSet.sync(a, b)
    s
  end
end
