defmodule DITCSet.IndependentTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Codec, Commit, History, Region, Requests}
  @scope {"n", "k", "1"}

  defp copy(term), do: :erlang.binary_to_term(:erlang.term_to_binary(term), [:safe])

  defp cleared(path, height) do
    h = History.singleton(nil, [{path, height, height}], :sparse)
    DITCSet.record(@scope, h, %{})
  end

  defp merge(a, b) do
    assert {:ok, r} = DITCSet.sync(a, b)
    r
  end

  defp nested(height), do: cleared(<<1::1, 0::7>>, height)

  test "one-sided additions must be masked by a later whole-height clear" do
    old = merge(cleared(<<>>, 4), nested(2))

    for r <- [merge(old, nested(9)), merge(nested(9), copy(old))] do
      # A stale maximum would leave a duplicate nine in the descendant.
      whole = cleared(<<>>, 9)
      expected = merge(merge(cleared(<<>>, 4), whole), nested(2))
      assert merge(r, whole) == expected
      assert merge(whole, r) == expected
      {_, left, right} = expected.history.region
      assert {left, right} == nested(2).history.region
    end
  end

  test "a restored clear masks descendants and wire decode ignores removal hints" do
    r = merge(cleared(<<>>, 3), nested(8))
    {:ok, s, _} = Commit.new("n", "a")
    {:ok, s} = Commit.sync(s, r)
    {:ok, p} = Commit.propose(s, "a", "clear", {:clear, DITCSet.context(r)})
    {:ok, s, o} = Commit.decide(s, p)
    whole = cleared(<<>>, 8)
    expected = merge(cleared(<<>>, 3), whole)

    for hint <- [nil, {:below, 1}, {:below, 99}] do
      stale = %{r | removed: hint}
      {:ok, bytes} = Codec.encode(stale)
      assert {:ok, ^r} = Codec.decode(bytes, @scope, :record, fn ^bytes, _, _ -> :ok end)
      assert merge(stale, whole) == expected
    end

    for mode <- [:lazy, :eager] do
      assert {:ok, restored} = Commit.restore(copy(Commit.snapshot(s)), mode)
      assert {:ok, ^restored, ^o} = Commit.recover(restored, @scope, "a", "clear")
      assert {:ok, ^r} = Commit.read(restored, @scope)
      assert merge(restored.records[@scope], whole) == expected
    end
  end

  test "ascending and descending root deliveries preserve every residual and branch" do
    cells = for i <- 0..31//2, do: cleared(<<i::5>>, 1)
    initial = Enum.reduce(cells, &merge/2)

    for order <- [2..35, 35..2//-1] do
      Enum.reduce(order, {initial, MapSet.new()}, fn h, {prior, heights} ->
        packet = cleared(<<>>, h)
        updated = merge(copy(prior), packet)
        assert updated == merge(packet, prior)
        assert updated == merge(updated, packet)
        known = MapSet.put(heights, h)
        {root, l, r} = updated.history.region
        assert {l, r} == initial.history.region

        refute DITCSet.contains?(prior, {"n", <<>>, h})

        for j <- 1..36 do
          assert Region.member?(root, j) == MapSet.member?(known, j)
        end

        {updated, known}
      end)
    end
  end

  test "both v2 orientations stop lifting at a short prefix and keep the terminal singleton" do
    for side <- [0, 1], stop <- [7, 8, 9, 11] do
      child = <<0, 0, 4, 2, 2, 4, 4, 6, 6, 8, 8>>

      tree =
        Enum.reduce([10, stop], child, fn p, acc ->
          sibling = <<0, p, 0>>

          if side == 0,
            do: <<1, acc::binary, sibling::binary>>,
            else: <<1, sibling::binary, acc::binary>>
        end)

      bytes = <<2, 2, 1, ?n, 1, ?k, 1, ?1, tree::binary, 0>>
      assert {:ok, t} = Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)
      outer = if side == 0, do: <<1::1>>, else: <<>>

      for h <- 1..12 do
        assert DITCSet.contains?(t, {"n", outer, h}) == h <= stop
      end

      assert {:ok, ^bytes} = Codec.encode(copy(t))
      # A real update through the general path must preserve the frozen gaps.
      {:ok, new} = DITCSet.combine(t, DITCSet.context(cleared(<<>>, 13)))
      assert DITCSet.contains?(new, {"n", outer, 13})
      refute DITCSet.contains?(t, {"n", outer, 13})
    end
  end

  defp uint(n) when n < 128, do: n
  defp uint(n), do: [128 + rem(n, 128), uint(div(n, 128))]

  test "v2 prefix subtraction preserves nonzero bases and wide endpoints" do
    for base <- [0, 2],
        h <- [20, Integer.pow(2, 512)],
        p <- [h - 1, h, h + 1, h + 5],
        side <- [0, 1] do
      child = [0, base, 2, 6, 9, uint(h - 3), uint(h)]
      sibling = [0, uint(p), 0]
      pair = if side == 0, do: [child, sibling], else: [sibling, child]
      bytes = IO.iodata_to_binary([2, 2, 1, ?n, 1, ?k, 1, ?1, 1, pair, 0])
      assert {:ok, t} = Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)
      assert {:ok, ^bytes} = Codec.encode(copy(t))

      for {point, i} <- [{<<>>, 0}, {<<1::1>>, 1}],
          j <- Enum.to_list(1..10) ++ Enum.to_list((h - 4)..(h + 6)) do
        expected = if i == side, do: j <= base or j in 6..9 or j in (h - 3)..h, else: j <= p
        assert DITCSet.contains?(t, {"n", point, j}) == expected
      end
    end
  end

  test "lifting across a directory split preserves the original intervals and verifier input" do
    for size <- [128, 129, 192], side <- [:left, :right] do
      leaf = [0, 0, uint(size), for(i <- 1..size, do: [uint(i * 2), uint(i * 2)])]
      top = 2 * size

      tree =
        Enum.reduce([top, top + 1, top + 3], leaf, fn p, child ->
          prefix = [0, uint(p), 0]
          if side == :left, do: [1, child, prefix], else: [1, prefix, child]
        end)

      bytes = IO.iodata_to_binary([2, 2, 1, ?n, 1, ?k, 1, ?1, tree, 0])

      assert {:ok, token} =
               Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)

      assert {:ok, ^bytes} = Codec.encode(copy(token))
      tip = if side == :left, do: <<>>, else: <<7::3>>

      for h <- 1..(top + 4) do
        assert DITCSet.contains?(token, {"n", tip, h}) == (h <= top and rem(h, 2) == 0)
      end

      assert {:error, :malformed} =
               Codec.decode(bytes <> <<0>>, @scope, :token, fn _, _, _ ->
                 flunk("trailing data")
               end)
    end
  end

  test "missing transitive evidence fences a staged command even with a same-size decoy" do
    {:ok, state, root} = Commit.new("n", "a")

    {state, _, saved} =
      Enum.reduce(1..257, {state, root, nil}, fn i, {s, rev, saved} ->
        {:ok, r} = Commit.read(s, @scope)
        cmd = {:put, rev, DITCSet.context(r), <<i::16>>, :exact}
        {:ok, p} = Commit.propose(s, "a", <<i::16>>, cmd)
        {:ok, t, %{revisions: [next]} = receipt} = Commit.decide(s, p)
        {t, next, if(i == 192, do: {cmd, receipt}, else: saved)}
      end)

    id = <<192::16>>
    {cmd, receipt} = saved
    source = Requests.storage_key({@scope, "a", <<4::16>>})
    other = Requests.storage_key({@scope, "b", <<4::16>>})

    for mode <- [:lazy, :eager] do
      {:ok, s} = Commit.restore(copy(Commit.snapshot(state)), mode)
      assert {:ok, ^s, ^receipt} = Commit.retry(s, "a", id, copy(cmd))
      {:ok, p} = Commit.propose(s, "a", id, cmd)
      {entry, rest} = Map.pop!(s.requests, source)

      for damaged <- [
            Map.put(rest, other, entry),
            Map.put(
              rest,
              source,
              {{:void, {"n", 42}}, %Commit.Outcome{effect: :ownership, revisions: []}}
            )
          ] do
        assert map_size(damaged) == map_size(s.requests)
        bad = %{s | requests: damaged}
        assert {:error, :indeterminate} = Commit.recover(bad, @scope, "a", id)
        assert {:error, :indeterminate} = Commit.decide(bad, p)
        assert {:error, :indeterminate} = Commit.retry(bad, "a", id, cmd)
        assert {:error, :indeterminate} = Commit.propose(bad, "a", id, cmd)
      end
    end
  end
end
