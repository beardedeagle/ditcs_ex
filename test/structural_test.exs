defmodule DITCSet.StructuralTest do
  use ExUnit.Case, async: false
  alias DITCSet.{Clock, Codec, Commit, History, Positions, Region}
  @scope {"n", "k", "1"}
  @empty {0, []}
  defp copy(x), do: :erlang.binary_to_term(:erlang.term_to_binary(x), [:safe])
  defp record(t), do: DITCSet.record(@scope, %History{region: t}, %{})

  defp sync(a, b) do
    {:ok, result} = DITCSet.sync(a, b)
    result
  end

  defp work(f) do
    :erlang.garbage_collect()
    {:reductions, x} = Process.info(self(), :reductions)
    result = f.()
    {:reductions, y} = Process.info(self(), :reductions)
    {result, y - x}
  end

  test "three complementary labels mask an entire subtree in either direction" do
    [a, b, c] =
      for start <- 1..3,
          do: Region.leaf(0, for(i <- 0..191, do: {3 * i + start + 3, 3 * i + start + 3}))

    full = Region.leaf(0, [{4, 579}])
    x = record({a, {b, c, @empty}, @empty})
    grid = Enum.reduce(1..8, {full, @empty}, fn _, acc -> {acc, acc} end)
    y = record({{grid, @empty}, @empty})
    {z, cost} = work(fn -> sync(x, y) end)
    assert x == z
    assert x == sync(y, x)
    assert cost < 100_000

    assert DITCSet.contains?(
             sync(z, record({{Region.leaf(0, [{580, 580}]), @empty}, @empty})),
             {"n", <<>>, 580}
           )
  end

  defp owner(w, 0, acc), do: {w, acc}

  defp owner(w, d, acc) do
    {:ok, l, r} = Clock.fork(w)
    owner(l, d - 1, [r | acc])
  end

  test "deep exact repetitions and a rejoined sparse fill avoid rebuilding all paths" do
    {:ok, w} = Clock.seed("n")
    e = record(@empty)
    {a, others} = owner(w, 384, [])
    {:ok, a, r, _} = DITCSet.put(a, e, DITCSet.blind(e), "a")

    {{a, r}, cost} =
      work(fn ->
        Enum.reduce(2..96, {a, r}, fn h, {a, r} ->
          {:ok, a, r, d} = DITCSet.put(a, r, DITCSet.blind(e), "v")
          assert d.live == %{{"n", <<>>, h} => "v"}
          {a, r}
        end)
      end)

    assert cost < 80_000

    root =
      Enum.reduce(others, a, fn b, w ->
        {:ok, w} = Clock.join(w, b)
        w
      end)

    {:ok, next, dot, paths} = Clock.event(root)
    assert length(paths) == 384

    {{:ok, ^next, result, delta}, cost} =
      work(fn -> DITCSet.put(root, r, DITCSet.blind(e), "b", :sparse) end)

    assert delta.live == %{dot => "b"}
    assert result == sync(r, delta)
    assert cost < 75_000
  end

  test "a stale read cannot delete a suffix and a damaged sum is rebuilt on restore" do
    {:ok, w} = Clock.seed("n")
    e = record(@empty)
    {:ok, w, r, _} = DITCSet.put(w, e, DITCSet.blind(e), "x", :sparse)
    token = copy(DITCSet.context(r))

    {{_, r}, cost} =
      work(fn ->
        Enum.reduce(2..1025, {w, r}, fn _, {w, r} ->
          {:ok, w, r, _} = DITCSet.put(w, r, token, "a", :sparse)
          {w, r}
        end)
      end)

    assert cost < 300_000
    assert map_size(r.live) == 1024
    refute Map.has_key?(r.live, {"n", <<>>, 1})
    {:ok, s, _} = Commit.new("n", "a")
    {:ok, s} = Commit.sync(s, r)
    {tag, n, image} = Commit.snapshot(s)
    bad = %{r | positions: %{origin_mass: 0}}
    assert {:ok, recovered} = Commit.restore({tag, n, %{image | records: %{@scope => bad}}})
    assert {:ok, ^r} = Commit.read(recovered, @scope)
    {:ok, packet} = Codec.encode(r)

    assert {:ok, ^r} =
             Codec.decode(packet, @scope, :record, fn ^packet, @scope, :record -> :ok end)
  end

  test "a remote root run reuses one residual layer and removes it only on overlap" do
    leaf = {1, []}
    tree = Enum.reduce(1..9, {leaf, @empty}, fn _, x -> {x, x} end)
    a = record(tree)

    for order <- [2..128, 128..2//-1] do
      {z, cost} =
        work(fn ->
          Enum.reduce(order, a, fn i, r ->
            t = record(Region.leaf(0, [{i, i}]))
            sync(t, r)
          end)
        end)

      assert cost < 100_000
      assert DITCSet.contains?(z, {"n", <<>>, 1})
      refute DITCSet.contains?(z, {"n", <<1::10>>, 1})
      assert sync(copy(z), record(leaf)) == record({128, []})
      {:ok, packet} = Codec.encode(z)

      assert {:ok, ^z} =
               Codec.decode(packet, @scope, :record, fn ^packet, @scope, :record -> :ok end)
    end
  end

  test "prefix siblings retain linear detached size after combination, edits and decoding" do
    tip = Region.from_entries(0, Enum.to_list(2..512//2))

    for side <- [0, 1] do
      make = fn t, with_read ->
        Enum.reduce(1..256, t, fn i, r ->
          p = if with_read, do: {512 + i, []}, else: @empty
          put_elem({p, p}, side, r)
        end)
        |> record()
      end

      a = make.(tip, false)
      b = make.(@empty, true)

      for r <- [sync(a, b), sync(b, a), sync(copy(sync(a, b)), make.({1, []}, false))] do
        {:ok, wire} = Codec.encode(r)
        assert :erlang.external_size(r) < byte_size(wire) * 8

        assert {:ok, ^r} =
                 Codec.decode(wire, @scope, :record, fn ^wire, @scope, :record -> :ok end)

        assert DITCSet.contains?(r, {"n", if(side == 0, do: <<1::1>>, else: <<>>), 767})
        refute DITCSet.contains?(r, {"n", if(side == 0, do: <<1::1>>, else: <<>>), 769})
      end
    end
  end

  test "pairs and sorted groups split after a shared prefix including implicit zero bits" do
    p = <<1::510>>
    a = <<p::bitstring, 1::1>>
    b = <<p::bitstring, 1::1, 1::1>>
    pair = [{"n", b, 42}, {"n", a, 42}]
    assert Positions.new(pair) == Positions.new(Enum.reverse(pair))
    dots = for x <- [p, a, b], do: {"n", x, 42}
    idx = Positions.new(dots)
    h = %History{cloud: MapSet.new(dots), positions: idx}
    t = DITCSet.context(DITCSet.record(@scope, h, %{}))
    {:ok, wire} = Codec.encode(t)
    assert {:ok, ^t} = Codec.decode(wire, @scope, :token, fn ^wire, @scope, :token -> :ok end)
  end

  defp issue(s, id, cmd) do
    {:ok, p} = Commit.propose(s, "a", id, cmd)
    {:ok, s, o} = Commit.decide(s, p)
    {s, o}
  end

  defp chain(n, lag) do
    {:ok, s, r} = Commit.new("n", "a")

    {s, _, _, log} =
      Enum.reduce(1..n, {s, r, DITCSet.context(record(@empty)), []}, fn i, {s, r, h, log} ->
        {:ok, current} = Commit.read(s, @scope)
        read = DITCSet.context(current)
        cmd = {:put, r, if(lag, do: h, else: read), "v", :exact}
        {s, %{revisions: [r]} = o} = issue(s, <<i::32>>, cmd)
        {s, r, read, [{i, o} | log]}
      end)

    {s, log}
  end

  test "one-behind inputs share immutable additions and keep the supplied read" do
    {s, log} = chain(512, true)
    image = Commit.snapshot(s)
    assert :erlang.external_size(image) < 180_000

    for mode <- [:lazy, :eager] do
      assert {:ok, t} = Commit.restore(copy(image), mode)

      for {i, o} <- log do
        assert {:ok, ^t, ^o} = Commit.recover(t, @scope, "a", <<i::32>>)
        refute DITCSet.contains?(o.effect, {"n", <<>>, i - 1})
      end
    end
  end

  test "independent recovery on an immutable restored ledger avoids a second ancestry walk" do
    {s, log} = chain(512, false)

    for mode <- [:lazy, :eager] do
      {:ok, t} = Commit.restore(copy(Commit.snapshot(s)), mode)

      {_, cost} =
        work(fn ->
          for {i, o} <- log do
            assert {:ok, ^t, ^o} = Commit.recover(t, @scope, "a", <<i::32>>)
          end
        end)

      assert cost < 400_000
    end
  end

  test "arbitrary deep forks preserve every revision and compress the private path" do
    {:ok, s, r} = Commit.new("n", "a")

    {s, _, log} =
      Enum.reduce(1..1024, {s, r, []}, fn i, {s, r, log} ->
        {s, o} = issue(s, <<i::32>>, {:fork, r, "a"})
        {s, Enum.at(o.revisions, rem(i, 2)), [{i, o} | log]}
      end)

    image = Commit.snapshot(s)
    assert :erlang.external_size(image) < 250_000
    assert {:ok, ^s} = Commit.restore(copy(image))
    for {i, o} <- log, do: assert({:ok, ^s, ^o} = Commit.recover(s, :ownership, "a", <<i::32>>))
  end

  test "alternating anonymous histories share by exact value for one caller" do
    {:ok, s, r} = Commit.new("n", "a")
    {:ok, w} = Clock.seed("n")
    {a, _} = owner(w, 96, [])

    snaps =
      for h <- 1..3 do
        w = Enum.reduce(1..h, a, fn _, w -> elem(Clock.event(w), 1) end)
        Clock.peek(w)
      end

    {s, _, log} =
      Enum.reduce(1..120, {s, r, []}, fn i, {s, r, log} ->
        snap = Enum.at(snaps, rem(i, 3))
        cmd = {:receive, r, copy(snap)}
        {s, %{revisions: [next]} = out} = issue(s, <<i>>, cmd)
        {s, next, [{i, cmd, out} | log]}
      end)

    image = Commit.snapshot(s)
    assert :erlang.external_size(image) < 40_000
    assert {:ok, ^s} = Commit.restore(copy(image))

    for {i, cmd, out} <- log do
      assert {:ok, ^s, ^out} = Commit.retry(s, "a", <<i>>, cmd)

      assert {:error, :request_conflict} =
               Commit.retry(s, "a", <<i>>, put_elem(cmd, 2, Enum.at(snaps, rem(i + 1, 3))))
    end
  end

  test "forked owners share a history but keep separate rights after restart and divergence" do
    {:ok, s, r} = Commit.new("n", "a")
    {:ok, w} = Clock.seed("n")
    {a, _} = owner(w, 256, [])
    {:ok, w, _, _} = Clock.event(a)
    {s, %{revisions: [r]}} = issue(s, "init", {:receive, r, Clock.peek(w)})

    {s, rs} =
      Enum.reduce(1..7, {s, [r]}, fn _, {s, rs} ->
        Enum.reduce(rs, {s, []}, fn r, {s, out} ->
          {t, o} = issue(s, <<map_size(s.requests)::16>>, {:fork, r, "a"})
          {t, o.revisions ++ out}
        end)
      end)

    image = Commit.snapshot(s)
    assert :erlang.external_size(image) < 80_000
    assert {:ok, ^s} = Commit.restore(copy(image))
    [one, other | _] = rs
    {:ok, shared} = Commit.peek(s, one)
    {t, %{revisions: [next]}} = issue(s, "void", {:void, one})
    assert {:error, :stale} = Commit.peek(t, one)
    assert {:ok, ^shared} = Commit.peek(t, other)
    refute Commit.peek(t, next) == {:ok, shared}
    assert {:ok, ^t} = Commit.restore(copy(Commit.snapshot(t)))
  end

  test "a cyclic supplier does not provide a valid protected receipt" do
    {s, _} = chain(6, false)
    id = DITCSet.Requests.storage_key({@scope, "a", <<2::32>>})
    {tag, n, image} = Commit.snapshot(s)
    bad = %{image | requests: Map.update!(image.requests, id, &put_elem(&1, 1, id))}
    assert {:error, :indeterminate} = Commit.restore({tag, n, bad})
    assert {:error, :indeterminate} = DITCSet.Dependencies.check(bad)
  end

  test "a copied client's immutable input shares the preceding value after equality" do
    {:ok, s, r} = Commit.new("n", "a")

    {s, _, _} =
      Enum.reduce(1..384, {s, r, DITCSet.context(record(@empty))}, fn i, {s, r, previous} ->
        {:ok, current} = Commit.read(s, @scope)
        {next, o} = issue(s, <<i::32>>, {:put, r, copy(previous), "v", :exact})
        {next, hd(o.revisions), DITCSet.context(current)}
      end)

    assert :erts_debug.size_shared(s) < 180_000
  end

  test "an ancestor edit does not expand absolute columns into residual copies" do
    tip = Region.from_entries(0, Enum.to_list(2..256//2))

    for side <- [0, 1] do
      comb =
        Enum.reduce(1..128, tip, fn i, r ->
          p = {256 + i, []}
          put_elem({p, p}, side, r)
        end)

      {:ok, bytes} = Codec.encode(record(comb))
      {:ok, base} = Codec.decode(bytes, @scope, :record, fn _, _, _ -> :ok end)

      for h <- [1, 128, 255, 261, 391] do
        delta = record(Region.insert(@empty, <<>>, h, h))
        s = sync(base, delta)
        assert s == sync(delta, base)
        {:ok, wire} = Codec.encode(s)
        assert :erlang.external_size(s) < byte_size(wire) * 8
        assert {:ok, ^s} = Codec.decode(wire, @scope, :record, fn ^wire, _, _ -> :ok end)
        assert DITCSet.contains?(s, {"n", <<-1::128>>, h})
        assert DITCSet.contains?(s, {"n", <<>>, h})
      end
    end
  end

  test "losing the first supplier also fences the latest current receipt" do
    {s, [{i, _} | _]} = chain(40, false)
    first = DITCSet.Requests.storage_key({@scope, "a", <<1::32>>})
    damaged = %{s | requests: Map.delete(s.requests, first)}
    assert {:error, :indeterminate} = Commit.recover(damaged, @scope, "a", <<i::32>>)
  end

  test "a missing owner or out of range split cannot become a live right" do
    {:ok, s, r} = Commit.new("n", "a")

    {s, _} =
      Enum.reduce(1..32, {s, r}, fn i, {s, r} ->
        {s, o} = issue(s, <<i>>, {:fork, r, "a"})
        {s, hd(o.revisions)}
      end)

    {tag, n, image} = Commit.snapshot(s)
    {:groups, groups} = image.shares
    empty = %{image | shares: {:groups, Map.delete(groups, hd(Map.keys(groups)))}}
    assert {:error, :indeterminate} = Commit.restore({tag, n, empty})
    key = {:ownership, "a", <<31>>}
    bad = %{image | requests: Map.update!(image.requests, key, &put_elem(&1, 2, {key, 1}))}
    assert {:error, :indeterminate} = Commit.restore({tag, n, bad})
  end

  test "one-behind state also bounds a detached authority and does not require an unrelated receipt" do
    {s, log} = chain(512, true)
    key = DITCSet.Requests.storage_key({@scope, "a", <<21::32>>})
    {_, expected} = List.keyfind(log, 243, 0)
    other = %{s | requests: Map.delete(s.requests, key)}
    assert {:ok, ^other, ^expected} = Commit.recover(other, @scope, "a", <<243::32>>)
    assert :erlang.external_size(s) < 900_000
  end

  test "a group cannot transfer a right merely by changing its holder in an image" do
    {:ok, s, r} = Commit.new("n", "a")
    {s, %{revisions: [l, r]}} = issue(s, "fork", {:fork, r, "b"})
    {s, %{revisions: [new]}} = issue(s, "give", {:transfer, l, "c"})
    {tag, count, image} = Commit.snapshot(s)
    assert {:ok, ^s} = Commit.restore(copy({tag, count, image}))
    {:groups, groups} = image.shares
    [{key, {tree, [one, two]}}] = Map.to_list(groups)
    changed = %{image | shares: {:groups, %{key => {tree, [put_elem(one, 0, "wrong"), two]}}}}
    assert {:error, :indeterminate} = Commit.restore({tag, count, changed})
    assert {:error, :unauthorized} = Commit.propose(s, "a", "bad", {:join, new, r})
  end

  test "missing, cyclic and cross-scope input values cannot authorize a reply" do
    {s, _} = chain(32, true)
    {tag, n, image} = Commit.snapshot(s)
    key = DITCSet.Requests.storage_key({@scope, "a", <<7::32>>})
    other = DITCSet.Requests.storage_key({{"n", "other", "1"}, "a", <<7::32>>})
    row = Map.fetch!(image.values, key)

    for bad <- [
          Map.delete(image.values, key),
          Map.put(image.values, key, put_elem(row, 0, key)),
          Map.put(image.values, key, put_elem(row, 0, other)),
          Map.put(image.values, key, put_elem(row, 2, 99))
        ] do
      assert {:error, :indeterminate} = Commit.restore({tag, n, %{image | values: bad}})
    end
  end

  test "a low survivor defeats a suffix of equal size even after index threshold crossings" do
    {:ok, w} = Clock.seed("n")
    blank = record(@empty)

    {w, all, first, batch} =
      Enum.reduce(1..128, {w, blank, blank, blank}, fn i, {w, r, a, b} ->
        {:ok, w, r, d} = DITCSet.put(w, r, DITCSet.blind(blank), "v", :sparse)
        {w, r, if(i == 64, do: r, else: a), if(i in 2..65, do: sync(b, d), else: b)}
      end)

    {:ok, adverse, _} = DITCSet.clear(all, DITCSet.context(batch))
    assert map_size(adverse.live) == 64
    assert Map.has_key?(adverse.live, {"n", <<>>, 1})
    {:ok, _, result, d} = DITCSet.put(w, adverse, copy(DITCSet.context(first)), "b", :sparse)
    refute Map.has_key?(result.live, {"n", <<>>, 1})
    assert result == sync(adverse, d)
    assert Map.keys(result.live) |> Enum.map(&elem(&1, 2)) |> Enum.sort() == Enum.to_list(66..129)
  end

  test "a large interval crossing directory pivots preserves the separated last run" do
    for n <- [128, 129, 256, 512] do
      last = Integer.pow(2, n)
      tree = Region.from_entries(0, for(i <- 1..n, do: Integer.pow(2, i)))
      bridge = record({0, [{2, div(last, 2)}]})
      expected = record(Region.leaf(0, [{2, div(last, 2)}, {last, last}]))
      {actual, cost} = work(fn -> sync(record(tree), bridge) end)
      assert actual == expected
      assert sync(bridge, record(tree)) == expected
      assert cost < 50_000
      refute DITCSet.contains?(actual, {"n", <<>>, last - 1})
    end
  end

  test "receiving a higher sibling invalidates a focused cell before the next fill" do
    {:ok, w} = Clock.seed("n")
    {a, [b | _]} = owner(w, 96, [])
    {:ok, a, _, _} = Clock.event(a)
    b = Enum.reduce(1..13, b, fn _, w -> elem(Clock.event(w), 1) end)
    {:ok, a, dot, paths} = Clock.event(copy(a), Clock.peek(b))
    assert dot == {"n", <<>>, 13}
    assert paths == [{<<0::96>>, 2, 13}]
    assert {:ok, next, {"n", <<>>, 14}, [{<<0::96>>, 14, 14}]} = Clock.event(a)
    assert Clock.height(next, <<1::96>>) == 13
    {:ok, l, r} = Clock.fork(next)
    assert {:ok, joined} = Clock.join(l, r)
    assert Clock.peek(next) == Clock.peek(joined)
    assert Clock.leq?(next, joined) and Clock.leq?(joined, next)
  end

  test "repeated edits of another coordinate leave exact sum and ordinary positions consistent" do
    {:ok, w} = Clock.seed("n")
    blank = record(@empty)

    {w, r} =
      Enum.reduce(1..65, {w, blank}, fn _, {w, r} ->
        {:ok, w, r, _} = DITCSet.put(w, r, DITCSet.blind(blank), "v", :sparse)
        {w, r}
      end)

    {:ok, _, b} = Clock.fork(w)

    Enum.reduce(1..40, {b, r}, fn i, {b, r} ->
      {:ok, b, _, d} =
        DITCSet.put(
          b,
          blank,
          DITCSet.blind(blank),
          "u",
          if(rem(i, 2) == 0, do: :sparse, else: :exact)
        )

      with_point = sync(r, d)
      assert with_point.positions.origin_mass == 2145
      assert map_size(with_point.positions) == 2
      {:ok, cleared, _} = DITCSet.clear(with_point, DITCSet.context(d))
      assert cleared.live == r.live
      assert cleared.positions == %{origin_mass: 2145}
      {b, cleared}
    end)
  end

  test "a mixed residual layer loses only the spatial cells covered by the new root" do
    x = record({{{1, []}, @empty}, {@empty, {0, [{8, 8}]}}})

    for first <- [1, 7, 8] do
      incoming = record(Region.insert(@empty, <<>>, first, first + 2))
      result = sync(incoming, x)
      assert result == sync(copy(x), incoming)

      for i <- 0..3, h <- 1..11 do
        dot = {"n", DITCSet.Tree.endpoint(<<i::2>>), h}

        assert DITCSet.contains?(result, dot) ==
                 (h in first..(first + 2) or (i == 0 and h == 1) or (i == 3 and h == 8))
      end
    end
  end

  test "a split must advance the generation even before the branch is retired" do
    {:ok, s, r} = Commit.new("n", "a")

    {s, r} =
      Enum.reduce(1..23, {s, r}, fn i, {s, r} ->
        {s, o} = issue(s, <<i>>, {:fork, r, "a"})
        {s, hd(o.revisions)}
      end)

    {s, %{revisions: [l, r]}} = issue(s, <<24>>, {:fork, r, "a"})
    {s, _} = issue(s, "void", {:void, r})
    {s, _} = issue(s, "void2", {:void, l})
    {tag, n, image} = Commit.snapshot(s)
    key = {:ownership, "a", <<24>>}
    bad = %{image | requests: Map.update!(image.requests, key, &put_elem(&1, 1, 23))}
    assert {:error, :indeterminate} = Commit.restore({tag, n, bad})
  end

  test "a restored historical read recognizes its exact re-encoded token across spatial layouts" do
    t = {{{{1, []}, @empty}, {{1, []}, @empty}}, @empty}
    previous = DITCSet.context(record(t))
    {:ok, wire} = Codec.encode(previous)
    {:ok, decoded} = Codec.decode(wire, @scope, :token, fn ^wire, @scope, :token -> :ok end)
    {:ok, s, _} = Commit.new("n", "a")
    {s, original} = issue(s, "read", {:clear, previous})
    {_, n, image} = Commit.snapshot(s)
    {:ok, t} = Commit.restore(copy({:ditcset_snapshot_v1, n, image}))
    assert {:ok, _, ^original} = Commit.retry(t, "a", "read", {:clear, decoded})
    assert {:ok, p} = Commit.propose(t, "a", "read", {:clear, decoded})
    assert {:ok, _, ^original} = Commit.decide(t, p)

    assert {:error, :request_conflict} =
             Commit.retry(t, "a", "read", {:clear, DITCSet.context(record({1, []}))})
  end

  test "a split path cannot claim a shallower cell under the same numeric revision" do
    {:ok, s, r} = Commit.new("n", "a")

    {s, r} =
      Enum.reduce(1..22, {s, r}, fn i, {s, r} ->
        {s, o} = issue(s, <<i>>, {:fork, r, "a"})
        {s, hd(o.revisions)}
      end)

    {s, _} = issue(s, "give", {:transfer, r, "b"})
    {tag, n, image} = Commit.snapshot(s)
    {:groups, groups} = image.shares
    [{key, {tree, rows}}] = Map.to_list(groups)

    bad =
      Enum.map(rows, fn
        {"b", {:cell, 22, x}, g} -> {"b", {:cell, 1, x}, g}
        other -> other
      end)

    refute bad == rows

    assert {:error, :indeterminate} =
             Commit.restore({tag, n, %{image | shares: {:groups, %{key => {tree, bad}}}}})
  end

  test "a raw copy of an authority checks only actual ancestry for a short receipt" do
    {s, log} = chain(1024, false)
    {_, expected} = List.keyfind(log, 1, 0)
    detached = copy(s)
    id = <<1::32>>
    assert {:ok, ^detached, ^expected} = Commit.recover(detached, @scope, "a", id)
    key = DITCSet.Requests.storage_key({@scope, "a", id})
    missing = %{detached | requests: Map.delete(detached.requests, key)}
    assert {:error, :indeterminate} = Commit.recover(missing, @scope, "a", <<1024::32>>)
  end

  test "splitting any one prefix sibling preserves the compact tip in both orientations" do
    tip = Region.from_entries(0, Enum.to_list(2..256//2))

    for side <- [0, 1] do
      spine =
        Enum.reduce(1..128, tip, fn i, r ->
          p = {256 + i, []}
          put_elem({p, p}, side, r)
        end)

      {:ok, packet} = Codec.encode(record(spine))
      {:ok, base} = Codec.decode(packet, @scope, :record, fn ^packet, _, _ -> :ok end)

      for d <- [1, 64, 127, 128] do
        p = if side == 0, do: <<1::size(d), 1::1>>, else: <<-2::size(d), 1::1>>
        delta = record(Region.insert(@empty, p, 512, 512))
        changed = sync(base, delta)
        assert changed == sync(delta, base)
        assert DITCSet.contains?(changed, {"n", p, 512})

        refute DITCSet.contains?(
                 changed,
                 {"n",
                  DITCSet.Tree.endpoint(if(side == 0, do: <<1::size(d)>>, else: <<-2::size(d)>>)),
                  512}
               )

        {:ok, bytes} = Codec.encode(changed)
        assert :erlang.external_size(changed) < 8 * byte_size(bytes)
        assert {:ok, ^changed} = Codec.decode(bytes, @scope, :record, fn ^bytes, _, _ -> :ok end)
      end
    end
  end

  test "a common run inside a branching child stays factored on wire round trip" do
    t = Region.from_entries(0, [6, 8, 10, 12])
    # Construct the final common cover by adding height 10 to the right child.
    start = record({{0, {6, 8, 12}}, {5, {7, {9, 11}}}, {{1, []}, @empty}})
    delta = record({@empty, {0, [{10, 10}]}})
    result = sync(start, delta)
    assert result.history.region == {t, {5, {7, 9, 11}}, {{1, []}, @empty}}
    {:ok, b} = Codec.encode(result)
    assert {:ok, ^result} = Codec.decode(b, @scope, :record, fn ^b, _, _ -> :ok end)
  end

  test "opposing removals at the origin do not rebuild a spatial trie" do
    {:ok, w} = Clock.seed("n")
    e = record(@empty)

    {_, {odds, evens}, {a, b}} =
      Enum.reduce(1..1024, {w, {e, e}, {e, e}}, fn h, {w, all, first} ->
        {:ok, w, _, d} = DITCSet.put(w, e, DITCSet.blind(e), "v", :sparse)
        side = rem(h + 1, 2)
        updated = put_elem(all, side, sync(elem(all, side), d))
        {w, updated, if(h <= 8, do: updated, else: first)}
      end)

    {:ok, left, _} = DITCSet.clear(odds, DITCSet.context(a))
    {:ok, right, _} = DITCSet.clear(evens, DITCSet.context(b))
    x = sync(left, b)
    y = sync(right, a)
    {r, cost} = work(fn -> sync(x, y) end)
    assert r.live == Map.new(9..1024, &{{"n", <<>>, &1}, "v"})
    assert r.positions == %{origin_mass: Enum.sum(9..1024)}
    assert r == sync(y, x)
    assert cost < 14_000

    # Two shared bindings must contribute once each.
    common = sync(sync(odds, b), sync(evens, a))
    assert common.positions == %{origin_mass: Enum.sum(1..1024)}
  end

  test "one-sided residuals survive independent clears without repeating the unary path" do
    {:ok, empty} = DITCSet.new("n", "k", "1")
    {:ok, seed} = Clock.seed("n")

    for side <- [0, 1] do
      {leaf, others} =
        Enum.reduce(1..128, {seed, []}, fn _, {w, rest} ->
          {:ok, l, r} = Clock.fork(w)
          if side == 0, do: {l, [r | rest]}, else: {r, [l | rest]}
        end)

      {:ok, leaf, first, _} = DITCSet.put(leaf, empty, DITCSet.blind(empty), "first", :sparse)
      [dot] = Map.keys(first.live)
      {:ok, _, old} = DITCSet.clear(first, DITCSet.context(first))

      root =
        Enum.reduce(others, leaf, fn w, a ->
          {:ok, joined} = Clock.join(a, w)
          joined
        end)

      {:ok, root, _, _} = Clock.event(root)

      {clears, _} =
        Enum.map_reduce(2..129, root, fn h, w ->
          {:ok, next, r, _} = DITCSet.put(w, empty, DITCSet.blind(empty), "new", :sparse)
          assert Map.has_key?(r.live, {"n", <<>>, h})
          {:ok, _, clear} = DITCSet.clear(r, DITCSet.context(r))
          {clear, next}
        end)

      for path <- [clears, Enum.reverse(clears)] do
        {z, cost} = work(fn -> Enum.reduce(path, copy(old), &sync/2) end)
        assert cost < 100_000
        assert DITCSet.contains?(z, dot)
        gap = if side == 0, do: <<1::1>>, else: <<>>
        refute DITCSet.contains?(z, {"n", gap, 1})
        assert sync(z, first).live == %{}
        assert {:ok, bytes} = Codec.encode(z)

        assert {:ok, ^z} =
                 Codec.decode(bytes, @scope, :record, fn ^bytes, @scope, :record -> :ok end)

        for h <- 2..129, do: assert(DITCSet.contains?(z, {"n", gap, h}))
      end
    end
  end

  test "the verified latest receipt needs no walk from an earlier root" do
    {s, [{i, original} | _]} = chain(1024, false)

    for state <- [s, elem(Commit.restore(copy(Commit.snapshot(s))), 1)] do
      {answer, cost} = work(fn -> Commit.recover(state, @scope, "a", <<i::32>>) end)
      assert {:ok, ^state, ^original} = answer
      assert cost < 180
      token = DITCSet.context(original.effect)

      assert {:error, :request_conflict} =
               Commit.retry(state, "a", <<i::32>>, {:put, {"n", 0}, token, "v", :exact})
    end
  end
end
