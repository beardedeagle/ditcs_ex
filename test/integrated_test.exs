defmodule DITCSet.IntegratedTest do
  use ExUnit.Case, async: false
  alias DITCSet.{Clock, Commit}
  @scope {"n", "k", "i"}

  defp copy(term), do: :erlang.binary_to_term(:erlang.term_to_binary(term), [:safe])

  defp decide(s, who, command) do
    id = <<map_size(s.requests)::32>>
    {:ok, p} = Commit.propose(s, who, id, command)
    {:ok, t, outcome} = Commit.decide(s, p)
    {t, outcome}
  end

  defp reject(image) do
    for mode <- [:lazy, :eager] do
      assert {:error, :indeterminate} = Commit.restore(copy(image), mode)
    end
  end

  test "spent, overlapping and misbound rights fail before a restored owner can issue" do
    {:ok, seed, root} = Commit.new("n", "a")
    {s, %{revisions: [l, r]}} = decide(seed, "a", {:fork, root, "b"})
    {s, %{revisions: [ll, lr]}} = decide(s, "a", {:fork, l, "c"})
    {tag, n, image} = Commit.snapshot(s)
    {:groups, groups} = image.shares
    [{key, {0, rows}}] = Map.to_list(groups)

    for replacement <- [{"a", {1, 0}, 1}, {"c", {{0, 1}, 1}, 2}, {"b", {{0, 1}, 0}, 2}] do
      altered = [replacement | List.delete(rows, {"c", {{0, 1}, 0}, 2})]
      reject({tag, n, %{image | shares: {:groups, %{key => {0, altered}}}}})
    end

    reject({tag, n, %{image | shares: {:groups, %{key => {1, rows}}}}})

    for mode <- [:lazy, :eager] do
      assert {:ok, ^s} = Commit.restore(copy({tag, n, image}), mode)
      assert {:error, :stale} = Commit.peek(s, l)

      for {rev, holder, point} <- [{ll, "a", <<>>}, {lr, "c", <<1::2>>}, {r, "b", <<1::1>>}] do
        {_, %{effect: {:void, dot}}} = decide(s, holder, {:void, rev})
        assert dot == {"n", point, 1}
      end
    end
  end

  test "an ungrouped live stamp must agree with its actual decision and holder" do
    {:ok, seed, root} = Commit.new("n", "a")
    {:ok, empty} = Commit.read(seed, @scope)

    {s, %{revisions: [next]}} =
      decide(seed, "a", {:put, root, DITCSet.context(empty), "v", :exact})

    {tag, n, image} = Commit.snapshot(s)
    {"a", w, 1} = s.owners[next]

    for bad <- [
          seed.owners,
          %{next => {"b", w, 1}},
          %{next => {"a", w, 0}},
          %{next => {"a", %{w | tree: 0}, 1}},
          %{next => {"a", %{w | id: {1, 0}}, 1}}
        ] do
      reject({tag, n, %{image | owners: bad}})
    end

    reject({tag, n, %{image | requests: %{}, heads: %{}}} |> put_elem(1, 0))
    {s, %{revisions: [right, left]}} = decide(s, "a", {:fork, next, "a"})
    {s, %{revisions: [right]}} = decide(s, "a", {:void, right})
    {s, %{revisions: [left]}} = decide(s, "a", {:void, left})
    {tag, n, image} = Commit.snapshot(s)
    {_, x, g} = s.owners[right]
    {_, y, ^g} = s.owners[left]
    swapped = %{right => {"a", %{x | tree: y.tree}, g}, left => {"a", %{y | tree: x.tree}, g}}
    reject({tag, n, %{image | owners: swapped}})
    {joined, _} = decide(s, "a", {:join, right, left})
    assert {:ok, ^joined} = Commit.restore(copy(Commit.snapshot(joined)))
  end

  test "a full legacy PUT receipt advances authority and fences a spent parent" do
    {:ok, seed, root} = Commit.new("n", "a")
    {:ok, empty} = Commit.read(seed, @scope)
    token = DITCSet.context(empty)
    {s, o} = decide(seed, "a", {:put, root, token, "v", :sparse})
    [key] = Map.keys(s.requests)

    image =
      s
      |> Map.drop([:founder, :checkpoints, :received])
      |> Map.put(:requests, %{key => {{:put, token, "v", :sparse}, o}})

    for mode <- [:lazy, :eager] do
      assert {:ok, t} = Commit.restore(copy({:ditcset_snapshot_v1, 1, image}), mode)
      assert {:error, :stale} = Commit.peek(t, root)
      assert {:ok, ^t, ^o} = Commit.recover(t, @scope, "a", <<0::32>>)
      assert {:ok, _} = Commit.restore(copy(Commit.snapshot(t)), mode)
      {_, %{effect: {:void, {"n", "", 2}}}} = decide(t, "a", {:void, hd(o.revisions)})
    end

    reject({:ditcset_snapshot_v1, 1, %{image | owners: seed.owners}})

    reset = %{
      image
      | owners: seed.owners,
        requests: %{key => {{:put, token, "v", :sparse}, %{o | revisions: [root]}}}
    }

    reject({:ditcset_snapshot_v1, 1, reset})
  end

  test "unchanged receipts keep their group and divergent histories separate" do
    {:ok, seed, root} = Commit.new("n", "a")
    {:ok, zero} = Commit.peek(seed, root)
    {s, %{revisions: [l, r]}} = decide(seed, "a", {:fork, root, "b"})
    {s, %{revisions: [l2]}} = decide(s, "a", {:receive, l, zero})
    assert map_size(s.shares) == 2
    assert {:error, :stale} = Commit.peek(s, l)
    {s, %{revisions: [r]}} = decide(s, "b", {:void, r})
    {:ok, higher} = Commit.peek(s, r)
    {s, %{revisions: [l3]}} = decide(s, "a", {:receive, l2, higher})
    assert s.shares == %{}
    assert {:ok, ^s} = Commit.restore(copy(Commit.snapshot(s)))
    assert {:ok, t} = Commit.peek(s, l3)
    assert Clock.height(t, <<1::1>>) == 1
  end

  test "deep transfers carry split references without repeating both wide revisions" do
    {:ok, s, root} = Commit.new("n", "a")

    {s, rev, who} =
      Enum.reduce(1..1024, {s, root, "a"}, fn i, {s, rev, who} ->
        {s, split} = decide(s, who, {:fork, rev, who})
        child = Enum.at(split.revisions, rem(i, 2))
        next = if who == "a", do: "b", else: "a"
        {s, %{revisions: [rev]}} = decide(s, who, {:transfer, child, next})
        {s, rev, next}
      end)

    image = Commit.snapshot(s)
    assert :erlang.external_size(image) < 330_000
    assert {:ok, ^s} = Commit.restore(copy(image))
    {_, %{effect: {:void, {"n", _, 1}}}} = decide(s, who, {:void, rev})
  end

  defp series(n, interruptions) do
    {:ok, s, r} = Commit.new("n", "a")
    {:ok, blank} = Commit.read(s, @scope)

    Enum.reduce(1..n, {s, r, DITCSet.context(blank), []}, fn i, {s, r, lag, log} ->
      {:ok, current} = Commit.read(s, @scope)
      now = DITCSet.context(current)

      supplied =
        cond do
          interruptions == :current -> now
          interruptions == :blind and i == 2 -> DITCSet.blind(current)
          interruptions == :blind or i in interruptions -> now
          true -> lag
        end

      cmd = {:put, r, copy(supplied), "v", :exact}
      {t, %{revisions: [next]} = o} = decide(s, "a", cmd)
      {t, next, now, [{<<i - 1::32>>, cmd, o} | log]}
    end)
  end

  test "rolling reads restart after nonempty bases without substituting the joined head" do
    for interruptions <- [[2], [32], [2, 32, 63, 107]] do
      {s, _, _, log} = series(256, interruptions)
      image = Commit.snapshot(s)
      assert :erlang.external_size(image) < 145_000
      {:ok, r} = Commit.read(s, @scope)
      {cleared, _} = decide(s, "a", {:clear, DITCSet.context(r)})

      for mode <- [:lazy, :eager] do
        {:ok, t} = Commit.restore(copy(Commit.snapshot(cleared)), mode)

        for {<<j::32>> = id, cmd, out} <- log do
          assert {:ok, ^t, ^out} = Commit.retry(t, "a", id, copy(cmd))
          assert {:ok, ^t, ^out} = Commit.recover(t, @scope, "a", id)

          if j > 0,
            do: assert(DITCSet.contains?(out.effect, {"n", <<>>, j}) == (j + 1) in interruptions)
        end
      end
    end
  end

  test "clear and blind interruptions preserve verified independent receipt ancestry" do
    for schedule <- [:current, :blind] do
      {s, _, _, log} = series(512, schedule)
      {:ok, r} = Commit.read(s, @scope)
      {cleared, _} = decide(s, "a", {:clear, DITCSet.context(r)})

      for mode <- [:lazy, :eager] do
        {:ok, t} = Commit.restore(copy(Commit.snapshot(cleared)), mode)
        assert t.lineage != nil
        {:reductions, before} = Process.info(self(), :reductions)

        for {id, _, o} <- log do
          assert {:ok, ^t, ^o} = Commit.recover(t, @scope, "a", id)
        end

        {:reductions, after_calls} = Process.info(self(), :reductions)
        assert after_calls - before < 500_000
        [{id, cmd, _} | _] = log
        {:ok, p} = Commit.propose(t, "a", id, cmd)
        source = DITCSet.Requests.storage_key({@scope, "a", <<4::32>>})
        {entry, rest} = Map.pop!(t.requests, source)
        damaged = %{t | requests: Map.put(rest, "decoy", entry)}
        assert {:error, :indeterminate} = Commit.decide(damaged, p)
        assert {:error, :indeterminate} = Commit.recover(damaged, @scope, "a", id)
        {:ok, repaired, _} = Commit.recover(%{t | records: %{}}, @scope, "a", id)
        assert Map.has_key?(repaired.records, @scope)
        assert map_size(repaired.records[@scope].live) == 1
      end
    end
  end

  test "a stale materialization still needs the original effect after a clear" do
    {s, _, _, [{id, cmd, out} | _]} = series(96, :current)
    {:ok, read} = Commit.read(s, @scope)
    {s, _} = decide(s, "a", {:clear, DITCSet.context(read)})

    for mode <- [:lazy, :eager] do
      {:ok, t} = Commit.restore(copy(Commit.snapshot(s)), mode)
      {:ok, ticket} = Commit.propose(t, "a", id, cmd)
      stale = %{t | records: %{}}
      assert {:ok, repaired, ^out} = Commit.decide(stale, copy(ticket))
      assert Map.has_key?(repaired.records, @scope)
      assert repaired.records[@scope] == out.effect
      assert {:ok, ^repaired, ^out} = Commit.retry(repaired, "a", id, cmd)
      assert {:ok, ^t} = Commit.sync(t, out.effect)
    end
  end

  test "a substituted value supplier does not authorize a staged rolling retry" do
    {s, _, _, log} = series(96, [2, 32])

    for mode <- [:lazy, :eager] do
      {:ok, t} = Commit.restore(copy(Commit.snapshot(s)), mode)
      {id, cmd, out} = Enum.at(log, 10)
      assert {:ok, ^t, ^out} = Commit.retry(t, "a", id, cmd)
      {:ok, p} = Commit.propose(t, "a", id, cmd)
      key = DITCSet.Requests.storage_key({@scope, "a", <<36::32>>})
      assert Map.has_key?(t.values, key)
      {row, values} = Map.pop!(t.values, key)
      damaged = %{t | values: Map.put(values, "decoy", row)}
      assert {:error, :indeterminate} = Commit.decide(damaged, p)
      assert {:error, :indeterminate} = Commit.recover(damaged, @scope, "a", id)
      reject(Commit.snapshot(damaged))
    end
  end

  defp spatial(t), do: DITCSet.record(@scope, %DITCSet.History{region: t}, %{})
  defp merge(x, y), do: elem(DITCSet.sync(x, y), 1)

  defp roundtrip(x) do
    {:ok, b} = DITCSet.Codec.encode(x)
    {:ok, ^x} = DITCSet.Codec.decode(b, @scope, :record, fn ^b, @scope, :record -> :ok end)
  end

  test "independent root deliveries leave mixed heights untouched only outside the residual" do
    for order <- [1..256, 256..1//-1], levels <- [2, 4, 8] do
      cells = for i <- 0..255, do: {0, [{300 + 2 * rem(i, levels), 300 + 2 * rem(i, levels)}]}

      [initial] =
        Enum.reduce(1..8, cells, fn _, a ->
          Enum.chunk_every(a, 2)
          |> Enum.map(fn [x, y] -> DITCSet.Region.branch({0, []}, x, y) end)
        end)

      r = spatial(initial)
      {:reductions, a} = Process.info(self(), :reductions)

      s =
        Enum.reduce(order, r, fn h, t ->
          d = spatial(DITCSet.Region.insert({0, []}, <<>>, h, h))
          merge(t, d)
        end)

      {:reductions, b} = Process.info(self(), :reductions)
      assert b - a < 175_000
      roundtrip(s)

      for h <- [299, 300, 301, 302, 313, 320] do
        d = spatial({0, [{h, h}]})
        changed = merge(copy(s), d)
        assert changed == merge(d, s)
        assert changed == merge(changed, d)
        roundtrip(changed)

        for i <- 0..255, n <- [256, 257, 300, 301, 302, h, 315] do
          assert DITCSet.contains?(changed, {"n", <<i, 1::1>>, n}) ==
                   (n <= 256 or n == h or n == 300 + 2 * rem(i, levels))
        end
      end
    end
  end

  test "empty cells among mixed heights do not force a traversal on every disjoint root" do
    cells =
      for i <- 0..511 do
        h = 513 + rem(div(i, 2), 3)
        if rem(i, 2) == 0, do: {0, [{h, h}]}, else: {0, []}
      end

    [root] =
      Enum.reduce(1..9, cells, fn _, c ->
        Enum.chunk_every(c, 2) |> Enum.map(fn [x, y] -> DITCSet.Region.branch({0, []}, x, y) end)
      end)

    {:reductions, a} = Process.info(self(), :reductions)

    result =
      Enum.reduce(512..1//-1, spatial(root), fn h, r ->
        merge(spatial(DITCSet.Region.insert({0, []}, <<>>, h, h)), r)
      end)

    {:reductions, b} = Process.info(self(), :reductions)
    assert b - a < 180_000
    roundtrip(result)

    for i <- 0..511, h <- 512..516 do
      assert DITCSet.contains?(result, {"n", <<i::9, 1::1>>, h}) ==
               (h == 512 or (rem(i, 2) == 0 and h == 513 + rem(div(i, 2), 3)))
    end
  end

  test "editing either half of a fragmented column keeps one common tip" do
    empty = {0, []}
    tip = DITCSet.Region.from_entries(0, Enum.to_list(2..384//2))

    for side <- [0, 1], half <- [0, 1] do
      tree =
        Enum.reduce(1..160, tip, fn i, t ->
          p = {384 + i, []}

          DITCSet.Region.expanded_branch(
            elem(put_elem({p, p}, side, t), 0),
            elem(put_elem({p, p}, side, t), 1)
          )
        end)

      path = if side == 1, do: <<-1::160>>, else: <<0::160>>

      Enum.reduce([386, 388, 390], spatial(tree), fn h, r ->
        edit = spatial(DITCSet.Region.insert(empty, <<path::bitstring, half::1>>, h, h))
        changed = merge(copy(r), edit)
        assert changed == merge(edit, r)
        assert :erts_debug.flat_size(changed) < 10_000
        roundtrip(changed)

        for part <- [0, 1], n <- 1..391 do
          expected = rem(n, 2) == 0 and (n <= 384 or (part == half and n <= h))

          assert DITCSet.contains?(changed, {"n", <<path::bitstring, part::1, 1::1>>, n}) ==
                   expected
        end

        changed
      end)
    end
  end

  test "restore discards misplaced minima below and above the index cutoff" do
    for count <- [2, 32, 33, 128] do
      {:ok, w} = Clock.seed("n")
      {:ok, e} = DITCSet.new("n", "k", "i")

      {w, r, read} =
        Enum.reduce(1..count, {w, e, nil}, fn _, {w, r, read} ->
          {:ok, w, r, _} = DITCSet.put(w, r, DITCSet.blind(e), "v", :sparse)
          {w, r, read || DITCSet.context(r)}
        end)

      {:ok, s, _} = Commit.new("n", "a")
      {:ok, s} = Commit.sync(s, r)
      {tag, n, image} = Commit.snapshot(s)
      bad = %{r | removed: {:minimum, count}}

      for mode <- [:lazy, :eager] do
        assert {:ok, t} =
                 Commit.restore(copy({tag, n, %{image | records: %{@scope => bad}}}), mode)

        assert {:ok, ^r} = Commit.read(t, @scope)
        {:ok, _, result, _} = DITCSet.put(w, t.records[@scope], read, "new", :sparse)
        refute Map.has_key?(result.live, {"n", <<>>, 1})
      end
    end
  end

  test "gapped stale reads preserve every later sibling at either coordinate" do
    {:ok, seed} = Clock.seed("n")
    {:ok, _, right} = Clock.fork(seed)
    {:ok, empty} = DITCSet.new("n", "k", "i")

    for {w, x} <- [{seed, <<>>}, {right, <<1::1>>}], mode <- [:exact, :sparse] do
      {w, r} =
        Enum.reduce(1..256, {w, empty}, fn _, {w, r} ->
          {:ok, w, r, _} = DITCSet.put(w, r, DITCSet.blind(r), "first", mode)
          {w, r}
        end)

      read = copy(DITCSet.context(r))

      {w, r} =
        Enum.reduce(257..305, {w, r}, fn i, {w, r} ->
          {:ok, w, r, d} = DITCSet.put(w, r, read, "later", mode)

          if i in [258, 270, 300] do
            {:ok, r, clear} = DITCSet.clear(r, DITCSet.context(d))
            assert merge(r, clear) == r
            {w, r}
          else
            {w, r}
          end
        end)

      {:reductions, a} = Process.info(self(), :reductions)

      {_, final} =
        Enum.reduce(306..817, {w, r}, fn _, {w, r} ->
          {:ok, w, r, _} = DITCSet.put(w, r, read, "later", mode)
          {w, r}
        end)

      {:reductions, b} = Process.info(self(), :reductions)
      if mode == :sparse, do: assert(b - a < 210_000)
      expected = Map.new(Enum.to_list(257..817) -- [258, 270, 300], &{{"n", x, &1}, "later"})
      assert final.live == expected
      roundtrip(final)
      assert merge(final, elem(DITCSet.prepare_clear(final, read), 1)) == final
    end
  end

  test "equivalent layouts preserve a covered exact retry after a nonempty read" do
    tree = {{{{1, []}, {0, []}}, {{1, []}, {0, []}}}, {0, []}}
    read = DITCSet.context(DITCSet.record(@scope, %DITCSet.History{region: tree}, %{}))
    {:ok, bytes} = DITCSet.Codec.encode(read)

    {:ok, decoded} =
      DITCSet.Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)

    refute read == decoded
    {:ok, s, root} = Commit.new("n", "a")
    {s, %{revisions: [r]}} = decide(s, "a", {:void, root})
    {s, o} = decide(s, "a", {:put, r, read, "v", :exact})
    {:ok, now} = Commit.read(s, @scope)
    {s, _} = decide(s, "a", {:clear, DITCSet.context(now)})
    {:ok, t} = Commit.restore(copy(Commit.snapshot(s)))
    assert {:ok, ^t, ^o} = Commit.retry(t, "a", <<1::32>>, {:put, r, decoded, "v", :exact})

    assert {:error, :request_conflict} =
             Commit.retry(t, "a", <<1::32>>, {:put, r, decoded, "z", :exact})
  end

  test "an isolated exact base never requires a second ledger for unrelated sparse steps" do
    {:ok, s, r} = Commit.new("n", "a")

    {s, _} =
      Enum.reduce(1..128, {s, r}, fn i, {s, r} ->
        {:ok, now} = Commit.read(s, @scope)
        mode = if rem(i, 2) == 1, do: :exact, else: :sparse
        {s, %{revisions: [next]}} = decide(s, "a", {:put, r, DITCSet.context(now), "v", mode})
        {s, next}
      end)

    {:ok, t} = Commit.restore(copy(Commit.snapshot(s)))
    assert is_nil(s.lineage)
    assert is_nil(t.lineage)

    assert {:ok, ^t, %{effect: %{live: %{{"n", "", 1} => "v"}}}} =
             Commit.recover(t, @scope, "a", <<0::32>>)
  end

  test "successive local clears can form columns without an intervening wire round trip" do
    {:ok, seed} = Clock.seed("n")
    empty = spatial({0, []})
    n = 48

    for side <- [0, 1], order <- [:inside, :outside] do
      {tip, siblings} =
        Enum.reduce(1..n, {seed, []}, fn _, {w, ws} ->
          {:ok, l, r} = Clock.fork(w)
          {elem({l, r}, side), [elem({l, r}, 1 - side) | ws]}
        end)

      {tip, first} = deliver(tip, empty, 2 * n, 2)

      all =
        siblings
        |> Enum.with_index(1)
        |> then(fn pairs -> if order == :inside, do: pairs, else: Enum.reverse(pairs) end)
        |> Enum.reduce(first, fn {w, i}, acc ->
          {_, total} = deliver(w, acc, 2 * n + i, 1)
          total
        end)

      {:ok, _, right} = Clock.fork(tip)
      {_, edit} = deliver(right, empty, 2, 2)
      a = DITCSet.context(all)
      b = DITCSet.context(edit)
      {:ok, final} = DITCSet.combine(copy(a), b)
      assert {:ok, ^final} = DITCSet.combine(b, a)
      assert :erts_debug.flat_size(final) < 32 * n
      result = merge(all, edit)
      assert DITCSet.context(result) == final
      roundtrip(result)
      path = if side == 0, do: <<0::size(n)>>, else: <<-1::size(n)>>

      for part <- [0, 1], h <- 1..(2 * n + 3) do
        assert DITCSet.contains?(final, {"n", <<path::bitstring, part::1, 1::1>>, h}) ==
                 (rem(h, 2) == 0 and h <= 2 * (n + part))
      end
    end
  end

  defp deliver(w, acc, count, stride) do
    empty = spatial({0, []})

    Enum.reduce(1..count, {w, acc}, fn i, {w, r} ->
      {:ok, next, _, d} = DITCSet.put(w, empty, DITCSet.blind(empty), "v", :sparse)
      {:ok, _, cut} = DITCSet.clear(empty, DITCSet.context(d))
      {next, if(rem(i, stride) == 0, do: merge(r, cut), else: r)}
    end)
  end

  test "deleting successive minima does not repeatedly traverse the surviving siblings" do
    {:ok, seed} = Clock.seed("n")
    {:ok, left, right} = Clock.fork(seed)
    empty = spatial({0, []})

    for writer <- [left, right] do
      {packets, _} =
        Enum.map_reduce(1..1024, writer, fn _, w ->
          {:ok, w, _, delta} = DITCSet.put(w, empty, DITCSet.blind(empty), "v", :sparse)
          {:ok, _, cut} = DITCSet.clear(empty, DITCSet.context(delta))
          {{delta, cut}, w}
        end)

      {writes, cuts} = Enum.unzip(packets)
      all = Enum.reduce(writes, empty, &merge/2)
      {:reductions, before} = Process.info(self(), :reductions)
      last = Enum.reduce(Enum.take(cuts, 960), all, &merge/2)
      {:reductions, after_calls} = Process.info(self(), :reductions)
      assert after_calls - before < 280_000
      assert last.removed == {:minimum, 961}
      expected = Map.new(Enum.drop(writes, 960), fn d -> hd(Map.to_list(d.live)) end)
      assert last.live == expected
      roundtrip(last)
      assert merge(last, all) == last
    end
  end

  test "clearing consecutive bottom batches scales with the number of deleted bindings" do
    {:ok, seed} = Clock.seed("n")
    {:ok, _, right} = Clock.fork(seed)

    for {writer, width} <- [{seed, 32}, {right, 33}] do
      small = batch_clear_cost(writer, width, 64)
      large = batch_clear_cost(writer, width, 256)
      assert large < 7 * small
    end
  end

  defp batch_clear_cost(writer, width, batches) do
    empty = spatial({0, []})

    {writes, _} =
      Enum.map_reduce(1..(width * batches), writer, fn _, current ->
        {:ok, next, _, delta} = DITCSet.put(current, empty, DITCSet.blind(empty), "v", :sparse)
        {delta, next}
      end)

    groups =
      Enum.map(Enum.chunk_every(writes, width), fn group ->
        Enum.reduce(group, empty, &merge/2)
      end)

    initial = Enum.reduce(groups, empty, &merge/2)

    clears =
      for group <- Enum.drop(groups, -1) do
        {:ok, _, clear} = DITCSet.clear(empty, DITCSet.context(group))
        clear
      end

    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)
    result = Enum.reduce(clears, initial, &merge/2)
    {:reductions, after_calls} = Process.info(self(), :reductions)
    expected = Map.new(Enum.take(writes, -width), fn delta -> hd(Map.to_list(delta.live)) end)
    assert result.live == expected
    assert merge(initial, result) == result
    roundtrip(result)
    after_calls - before
  end

  test "merging fragmented inputs finds a nearby first survivor without enumerating siblings" do
    {:ok, empty} = DITCSet.new("n", "k", "i")
    {:ok, root} = Clock.seed("n")
    {:ok, _, right} = Clock.fork(root)

    for w <- [root, right], first <- [1, 32, 33, 96] do
      {packets, _} =
        Enum.map_reduce(1..256, w, fn i, writer ->
          {:ok, next, _, d} = DITCSet.put(writer, empty, DITCSet.blind(empty), "v", :sparse)
          {:ok, _, cut} = DITCSet.clear(empty, DITCSet.context(d))
          {if(i < first, do: cut, else: d), next}
        end)

      merge = fn d, r -> elem(DITCSet.sync(r, d), 1) end
      a = Enum.reduce(Enum.take_every(packets, 2), empty, merge)
      b = Enum.reduce(Enum.take_every(tl(packets), 2), empty, merge)
      live = Map.new(Enum.drop(packets, first - 1), fn d -> hd(Map.to_list(d.live)) end)
      probe = {DITCSet, :minimum, 2}
      assert :erlang.trace_pattern(probe, true, [:call_count]) == 1

      try do
        for {l, r} <- [{a, b}, {b, a}] do
          {:ok, joined} = DITCSet.sync(l, r)
          assert joined.live == live
          assert joined.removed == {:minimum, first}
        end

        {:call_count, calls} = :erlang.trace_info(probe, :call_count)
        if first <= 32, do: assert(calls == 0)
      after
        :erlang.trace_pattern(probe, false, [:call_count])
      end
    end
  end
end
