defmodule DITCSet.ScalingTest do
  use ExUnit.Case, async: false
  alias DITCSet.{Clock, Codec, Commit, Region}

  @scope {"n", "k", "i"}
  @empty {0, []}

  test "interior edits and duplicate removals do not recopy the survivor sequence" do
    for mode <- [:reverse, :repeat, :skew] do
      [a, b] =
        for size <- [512, 1024] do
          heights = Enum.map(1..size, &(&1 * 3))
          label = Region.leaf(0, Enum.map(heights, &{&1, &1}))

          {init, order} =
            case mode do
              :reverse -> {@empty, Enum.reverse(heights)}
              :repeat -> {label, heights}
              :skew -> {{label, @empty}, heights}
            end

          {result, work} =
            reductions(fn ->
              Enum.reduce(order, init, fn h, acc ->
                one = {0, [{h, h}]}

                if mode == :skew,
                  do: Region.add_fresh(acc, {@empty, one}, h),
                  else: Region.union(acc, one)
              end)
            end)

          assert result == label
          work
        end

      assert b < a * 3, inspect({mode, a, b})
    end
  end

  test "overlapping ranges, gaps and partial sibling promotion match explicit heights at every edit" do
    :rand.seed(:exsss, {4, 8, 1})
    order = Enum.shuffle(1..513)
    base = Enum.map(1..513, &{4 * &1, 4 * &1 + 1})
    left = Region.leaf(0, base)
    initial = MapSet.new(for {a, b} <- base, h <- a..b, do: h)

    Enum.reduce(order, {{left, @empty}, initial, MapSet.new()}, fn i, {region, a, b} ->
      {side, lo, hi} = if rem(i, 3) == 0, do: {0, 4 * i - 2, 4 * i}, else: {1, 4 * i, 4 * i + 2}
      added = Region.insert(@empty, <<side::1>>, lo, hi)
      next = Region.union(region, added)
      assert next == Region.union(added, region)
      assert next == Region.union(next, added)
      set = MapSet.new(lo..hi)
      {a, b} = if side == 0, do: {MapSet.union(a, set), b}, else: {a, MapSet.union(b, set)}

      for {cell, expected} <- [{0, a}, {1, b}], h <- (lo - 3)..(hi + 3) do
        assert Region.contains?(next, <<cell::1>>, h) == MapSet.member?(expected, h)
        assert Region.member?(Region.cover(next), h) == (h in a and h in b)
      end

      {next, a, b}
    end)
  end

  test "one inherited mask produces only the actual residuals on a long path" do
    [a, b] =
      for d <- [64, 128] do
        spine =
          Enum.reduce(1..d, @empty, fn i, t ->
            Region.node({0, [{2 * i + 1, 2 * i + 1}]}, t, @empty)
          end)

        peer = Region.insert(@empty, <<0::size(d)>>, 1, 2 * d + 2)
        {result, work} = reductions(fn -> Region.union(spine, peer) end)
        assert Region.union(peer, spine) == result

        for h <- 1..(2 * d + 2) do
          assert Region.contains?(result, <<>>, h)
          assert Region.contains?(result, <<1::1>>, h) == (h == 2 * d + 1)
        end

        work
      end

    assert b < a * 3
  end

  test "one height may remove many different points, with unequal opposing values rejected" do
    {:ok, w} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "i")

    owners =
      Enum.reduce(1..7, [w], fn _, ws ->
        Enum.flat_map(ws, fn owner ->
          {:ok, l, r} = Clock.fork(owner)
          [l, r]
        end)
      end)

    pairs =
      for {owner, i} <- Enum.with_index(owners) do
        {:ok, _, _, d} = DITCSet.put(owner, empty, DITCSet.blind(empty), <<i>>, :sparse)
        {:ok, _, _, e} = DITCSet.put(owner, empty, DITCSet.blind(empty), <<i>>, :exact)
        {d, e}
      end

    removed = Enum.take(pairs, 64) |> Enum.map(&elem(&1, 0)) |> Enum.reduce(&merge/2)
    {:ok, _, clear} = DITCSet.clear(removed, DITCSet.context(removed))
    all = Enum.map(pairs, &elem(&1, 1)) |> Enum.reduce(&merge/2)
    expected = Map.reject(all.live, fn {_, <<i>>} -> i < 64 end)

    for result <- [merge(clear, all), merge(all, clear)] do
      assert result.live == expected
      assert merge(result, removed) == result
      assert merge(result, all) == result
      {:ok, wire} = Codec.encode(result)

      assert {:ok, ^result} =
               Codec.decode(wire, @scope, :record, fn ^wire, @scope, :record -> :ok end)
    end

    {:ok, _, _, bad} = DITCSet.put(hd(owners), empty, DITCSet.blind(empty), "different", :sparse)
    assert {:error, :binding_conflict} = DITCSet.sync(bad, all)
  end

  test "a small retained field need not pin the entire verified transport" do
    key = :binary.copy("k", 65)
    {:ok, s} = DITCSet.new("n", key, "i")
    {:ok, w} = Clock.seed("n")
    {:ok, _, s, _} = DITCSet.put(w, s, DITCSet.context(s), :binary.copy("x", 262_144))
    {:ok, wire} = Codec.encode(s)
    transport = wire <> :binary.copy("y", 1_048_576)
    slice = binary_part(transport, 0, byte_size(wire))

    {:ok, decoded} =
      Codec.decode(slice, DITCSet.scope(s), :record, fn ^wire, _, :record -> :ok end)

    {:ok, clear, _} = DITCSet.clear(decoded, DITCSet.context(decoded))
    assert :binary.referenced_byte_size(elem(DITCSet.scope(clear), 1)) == byte_size(key)
  end

  test "shared and copied contexts do not require a full base per paired decision" do
    [a, b] =
      for n <- [128, 256] do
        {:ok, s, r} = Commit.new("n", "a")

        {s, _, log} =
          Enum.reduce(1..n//2, {s, r, []}, fn i, {s, r, log} ->
            {:ok, record} = Commit.read(s, @scope)
            token = DITCSet.context(record)

            Enum.reduce([token, copy(token)], {s, r, log}, fn c, {s, r, log} ->
              id = <<i::16, length(log)::16>>
              cmd = {:put, r, c, id, :exact}
              {:ok, p} = Commit.propose(s, "a", id, cmd)
              {:ok, t, %{revisions: [r]} = o} = Commit.decide(s, p)
              {t, r, [{id, cmd, o} | log]}
            end)
          end)

        image = Commit.snapshot(s)
        {:ok, cold} = Commit.restore(copy(image))
        assert {:ok, ^s} = Commit.warm(cold)

        for {id, cmd, o} <- log do
          assert {:ok, ^cold, ^o} = Commit.retry(cold, "a", id, cmd)
          assert {:ok, ^s, ^o} = Commit.recover(s, @scope, "a", id)
        end

        :erlang.external_size(image)
      end

    assert b < 3 * a
  end

  test "alternating clears and additions at the density threshold preserve every intermediate read" do
    for ns <- ["n", :binary.copy("n", 65)] do
      [small, large] =
        for n <- [64, 256] do
          {:ok, w} = Clock.seed(ns)
          {:ok, blank} = DITCSet.new(ns, "k", "i")

          {tokens, {s, w}} =
            Enum.map_reduce(1..(8 * n), {blank, w}, fn i, {s, w} ->
              {:ok, w, s, d} = DITCSet.put(w, s, DITCSet.blind(blank), <<i::32>>)
              {DITCSet.context(d), {s, w}}
            end)

          {cut, rest} = Enum.split(tokens, 3 * n)

          observed =
            Enum.reduce(cut, fn a, b ->
              {:ok, c} = DITCSet.combine(a, b)
              c
            end)

          {:ok, initial, _} = DITCSet.clear(s, observed)
          expected = Map.new((3 * n + 1)..(8 * n), fn i -> {{ns, <<>>, i}, <<i::32>>} end)

          {{result, _, _, live}, work} =
            reductions(fn ->
              Enum.reduce(1..n, {initial, w, rest, expected}, fn i, {r, w, ds, live} ->
                {r, ds, live} =
                  Enum.reduce(1..3, {r, ds, live}, fn j, {r, [c | ds], live} ->
                    {:ok, t, _} = DITCSet.clear(r, c)
                    live = Map.delete(live, {ns, <<>>, 3 * n + 3 * (i - 1) + j})
                    assert map_size(t.live) == map_size(live)
                    refute Map.has_key?(t.live, {ns, <<>>, 3 * n + 3 * (i - 1) + j})
                    {t, ds, live}
                  end)

                {r, w, live} =
                  Enum.reduce(1..8, {r, w, live}, fn j, {r, w, live} ->
                    {:ok, w, t, _} = DITCSet.put(w, r, DITCSet.blind(blank), <<i::32, j>>)
                    key = {ns, <<>>, 8 * n + 8 * (i - 1) + j}
                    live = Map.put(live, key, <<i::32, j>>)
                    assert map_size(t.live) == map_size(live)
                    assert Map.fetch!(t.live, key) == <<i::32, j>>
                    {t, w, live}
                  end)

                {r, w, ds, live}
              end)
            end)

          assert result.live == live
          {:ok, bytes} = Codec.encode(result)

          assert {:ok, ^result} =
                   Codec.decode(bytes, result.scope, :record, fn ^bytes, _, _ -> :ok end)

          work
        end

      assert large < small * 8, inspect({small, large})
    end
  end

  test "distinct points share wide inherited labels in filtering and wire validation" do
    [small, large] =
      for n <- [64, 256] do
        runs = Region.leaf(0, for(i <- 1..n, do: {4 * i, 4 * i}))
        tree = Region.node({1, []}, Region.node(runs, {{0, [{2, 2}]}, @empty}, @empty), @empty)
        dots = for j <- 1..n, k <- [3, 5], do: {"n", <<j::10, 1::1>>, k}
        h = Enum.reduce(dots, %DITCSet.History{region: tree}, &DITCSet.History.add_dot(&2, &1))
        c = %DITCSet.Token{scope: @scope, history: h}
        {:ok, b} = Codec.encode(c)
        {hits, u} = reductions(fn -> DITCSet.History.batch(dots, tree) end)
        assert hits == Enum.map(dots, &{&1, false})

        {{:ok, ^c}, v} =
          reductions(fn -> Codec.decode(b, @scope, :token, fn ^b, @scope, :token -> :ok end) end)

        for j <- [0, 1, 127, 128, 255, 256, 511, 512, 1023],
            height <- [1, 2, 4, 8, 4 * n, 4 * n + 4] do
          hit =
            height == 1 or (j < 128 and height == 2) or
              (j < 512 and rem(height, 4) == 0 and height <= 4 * n)

          d = {"n", <<j::10, 1::1>>, height}
          assert DITCSet.contains?(c, d) == hit
        end

        {u, v}
      end

    assert elem(large, 0) < 8 * elem(small, 0), inspect({small, large})
    assert elem(large, 1) < 8 * elem(small, 1), inspect({small, large})
  end

  test "a shared deep sibling below an unchanged unary prefix is skipped" do
    {:ok, w} = Clock.seed("n")
    w = Enum.reduce(1..16, w, fn _, u -> elem(Clock.fork(u), 1) end)
    {:ok, l, r} = Clock.fork(w)
    deep = Enum.reduce(1..512, l, fn _, u -> elem(Clock.fork(u), 1) end)
    {:ok, a, _, _} = Clock.event(deep)
    {:ok, s, _, _} = Clock.event(r, Clock.peek(a))
    {:ok, t, _, _} = Clock.event(s)

    for x <- [Clock.peek(s), copy(Clock.peek(s))] do
      {{:ok, ^t}, work} = reductions(fn -> Clock.observe(t, x) end)
      assert work < 3000
      assert Clock.leq?(x, t)
      refute Clock.leq?(t, x)
    end
  end

  test "fresh root writes after rejoining fragmented owners leave old cells alone" do
    for read <- [:current, :blind] do
      [a, b] =
        for d <- [7, 8] do
          {:ok, w} = Clock.seed("n")
          {:ok, empty} = DITCSet.new("n", "k", "i")
          {root, record} = fragments(w, empty, d)
          n = Integer.pow(2, d)
          {old, frozen} = DITCSet.get(record)
          assert map_size(old) == div(n, 2)
          assert Clock.height(root, <<>>) == 1

          {{writer, result}, work} =
            reductions(fn ->
              Enum.reduce(2..(n + 1), {root, record}, fn h, {w, s} ->
                token = if read == :current, do: DITCSet.context(s), else: DITCSet.blind(s)
                {:ok, w, s, _} = DITCSet.put(w, s, token, <<h::16>>, :sparse)
                {w, s}
              end)
            end)

          assert Clock.height(writer, <<>>) == n + 1

          for i <- 0..(div(n, 2) - 1) do
            point = <<i::size(d - 1), 1::1>>
            refute DITCSet.contains?(result, {"n", point, 1})
          end

          for dot <- Map.keys(old), do: assert(DITCSet.contains?(result, dot))
          added = Map.new(2..(n + 1), fn h -> {{"n", <<>>, h}, <<h::16>>} end)
          for dot <- Map.keys(added), do: refute(DITCSet.contains?(frozen, dot))

          assert result.live ==
                   if(read == :current,
                     do: Map.take(added, [{"n", <<>>, n + 1}]),
                     else: Map.merge(old, added)
                   )

          {:ok, bytes} = Codec.encode(result)

          assert {:ok, ^result} =
                   Codec.decode(bytes, @scope, :record, fn ^bytes, @scope, :record -> :ok end)

          work
        end

      assert b < 3 * a, inspect({read, a, b})
    end
  end

  test "every post-join client delta accounts for exactly its read and the issued write" do
    {:ok, w} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "i")
    {root, record} = fragments(w, empty, 5)
    initial = Map.keys(record.live)
    frozen = DITCSet.context(record)

    Enum.reduce(2..66, {root, record, record.live, initial}, fn h, {w, s, live, past} ->
      {read, observed} =
        case rem(h, 3) do
          0 -> {DITCSet.blind(s), []}
          1 -> {frozen, initial}
          2 -> {DITCSet.context(s), past}
        end

      dot = {"n", <<>>, h}
      mode = if rem(h, 4) == 0, do: :exact, else: :sparse
      expected = Map.put(Map.drop(live, observed), dot, <<h>>)
      {:ok, w, next, delta} = DITCSet.put(w, s, read, <<h>>, mode)
      assert delta.live == %{dot => <<h>>}
      assert next.live == expected
      assert merge(s, delta) == next
      assert merge(delta, next) == next
      refute DITCSet.contains?(frozen, dot)
      history = [dot | past]

      for d <- history do
        assert DITCSet.contains?(delta, d) == (d == dot or d in observed)
        assert DITCSet.contains?(next, d)
      end

      {:ok, bytes} = Codec.encode(next)

      assert {:ok, ^next} =
               Codec.decode(bytes, @scope, :record, fn ^bytes, @scope, :record -> :ok end)

      {w, next, expected, history}
    end)
  end

  defp fragments(w, empty, 1) do
    {:ok, l, r} = Clock.fork(w)
    {:ok, l, record, _} = DITCSet.put(l, empty, DITCSet.blind(empty), "old", :sparse)
    {:ok, r, _, _} = Clock.event(r)
    {:ok, root} = Clock.join(l, r)
    {root, record}
  end

  defp fragments(w, empty, depth) do
    {:ok, l, r} = Clock.fork(w)
    {l, a} = fragments(l, empty, depth - 1)
    {r, b} = fragments(r, empty, depth - 1)
    {:ok, root} = Clock.join(l, r)
    {root, merge(a, b)}
  end

  defp copy(t), do: :erlang.binary_to_term(:erlang.term_to_binary(t), [:safe])

  defp reductions(f) do
    :erlang.garbage_collect()
    {:reductions, a} = Process.info(self(), :reductions)
    value = f.()
    {:reductions, b} = Process.info(self(), :reductions)
    {value, b - a}
  end

  defp merge(a, b) do
    {:ok, s} = DITCSet.sync(a, b)
    s
  end
end
