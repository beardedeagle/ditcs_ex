defmodule DITCSet.ClosureTest do
  use ExUnit.Case, async: true
  import Bitwise
  alias DITCSet.{Clock, Codec, Commit, History, Positions, Region, Requests}
  @scope {"n", "k", "1"}

  test "every deep successor uses the original heap index and both joins restore the seed" do
    for pattern <- [0, 1, :alternating] do
      {:ok, s, root} = Commit.new("n", "a")

      {s, cur, _, siblings} =
        Enum.reduce(1..129, {s, root, 1, []}, fn i, {state, ref, index, rest} ->
          {state, %{revisions: [l, r]}} = decide(state, <<"fork", i>>, {:fork, ref, "a"})
          assert l == revision(i, index * 2)
          assert r == revision(i, index * 2 + 1)
          b = if pattern == :alternating, do: rem(i, 2), else: pattern

          if b == 0,
            do: {state, l, index * 2, [r | rest]},
            else: {state, r, index * 2 + 1, [l | rest]}
        end)

      {s, cur} =
        Enum.reduce(siblings, {s, cur}, fn sib, {state, ref} ->
          {state, %{revisions: [next]}} =
            decide(state, :erlang.term_to_binary(sib), {:join, sib, ref})

          {state, next}
        end)

      assert map_size(s.owners) == 1
      assert cur == revision(258, 1)
      {_, %{effect: {:void, dot}}} = decide(s, "void", {:void, cur})
      assert dot == {"n", <<>>, 1}
    end
  end

  test "a disconnected join after compressed forks preserves every cell of the first fill" do
    {:ok, w} = Clock.seed("n")

    {left, kept} =
      Enum.reduce(1..96, {w, []}, fn _, {owner, others} ->
        {:ok, l, r} = Clock.fork(owner)
        {l, [r | others]}
      end)

    {:ok, high, _, _} = Clock.event(hd(kept))
    {:ok, low, other} = Clock.fork(Enum.at(kept, 1))
    {:ok, other, _, _} = Clock.event(other)
    {:ok, high} = Clock.join(high, other)
    {:ok, joined} = Clock.join(left, low)
    {:ok, next, dot, ranges} = Clock.event(joined, Clock.peek(high))
    assert dot == {"n", <<>>, 1}
    assert ranges == [{<<0::96>>, 1, 1}, {<<2::96>>, 1, 1}]
    assert Clock.seen?(next, dot)
    {:ok, blank} = DITCSet.new("n", "k", "1")
    {:ok, observed} = Clock.observe(joined, Clock.peek(high))

    for mode <- [:exact, :sparse] do
      {:ok, ^next, _, d} = DITCSet.put(observed, blank, DITCSet.blind(blank), "v", mode)
      assert d.live == %{dot => "v"}
    end
  end

  test "wide local images preserve caller, namespace, user fields, revision and command exactly" do
    for size <- [0, 1, 16, 64, 65, 128, 513] do
      n = :binary.copy("n", size)
      k = {n, n, n}
      {:ok, s, root} = Commit.new(n, "a")
      {:ok, r} = Commit.read(s, k)
      cmd = {:put, root, DITCSet.context(r), n, :exact}
      {s, o} = decide(s, n, cmd)
      image = copy(Commit.snapshot(s))
      assert {:ok, ^s} = Commit.restore(image)
      assert {:ok, ^s, ^o} = Commit.retry(s, "a", n, cmd)
      assert {:error, :request_conflict} = Commit.retry(s, "a", n, put_elem(cmd, 3, n <> "x"))
      assert {:error, :indeterminate} = Commit.restore(put_elem(image, 1, 0))
    end
  end

  test "legacy private snapshots migrate packed runs, full receipts and nonzero coordinates" do
    dot = {"n", <<1::1>>, 2}
    xs = Enum.map(1..129, &(2 * &1))
    old = %{0 => List.to_tuple(Enum.take(xs, 128)), 1 => {258}}
    history = Map.delete(%History{region: {0, old}}, :positions)
    token = %DITCSet.Token{scope: @scope, history: history}

    result =
      Map.delete(
        %DITCSet{scope: @scope, live: %{dot => "v"}, history: history, removed: nil},
        :positions
      )

    {:ok, s, r} = Commit.new("n", "a")
    id = Requests.storage_key({@scope, "a", "id"})
    o = %Commit.Outcome{effect: result, revisions: [r]}

    data = %{
      s
      | requests: %{id => {{:put, token, "v", :sparse}, o}},
        records: %{@scope => result}
    }

    image = {:ditcset_snapshot_v1, 1, Map.drop(data, [:checkpoints, :received])}

    for mode <- [:lazy, :eager] do
      {:ok, current} = Commit.restore(copy(image), mode)
      {:ok, new} = Commit.read(current, @scope)
      assert new.positions == Positions.new([dot])
      assert Region.entries(new.history.region) == xs
      assert {:ok, ^current, %{effect: ^new}} = Commit.recover(current, @scope, "a", "id")
      {:ok, wire} = Codec.encode(new)

      assert {:ok, ^new} =
               Codec.decode(wire, @scope, :record, fn ^wire, @scope, :record -> :ok end)
    end
  end

  test "losing a shared receive supplier cannot validate a detached retry" do
    {:ok, s, root} = Commit.new("n", "a")
    {s, %{revisions: [l, r]}} = decide(s, "f", {:fork, root, "a"})
    {s, %{revisions: [l]}} = decide(s, "v", {:void, l})
    {:ok, snap} = Commit.peek(s, l)
    {s, %{revisions: [r]}} = decide(s, "source", {:receive, r, snap})
    cmd = {:receive, r, copy(snap)}
    {s, o} = decide(s, "again", cmd)
    {:ok, p} = Commit.propose(s, "a", "again", cmd)
    assert {:ok, ^s, ^o} = Commit.retry(s, "a", "again", cmd)
    broken = %{s | requests: Map.delete(s.requests, {:ownership, "a", "source"})}
    assert {:error, :indeterminate} = Commit.decide(broken, copy(p))
    assert {:error, :indeterminate} = Commit.recover(broken, :ownership, "a", "again")
    assert {:error, :indeterminate} = Commit.restore(Commit.snapshot(broken))
  end

  test "one-cell candidates exclude unrelated points through implicit zeros and collapse on removal" do
    dots = for i <- 1..255, do: {"n", DITCSet.Tree.endpoint(<<i>>), 7}
    index = Positions.new(dots)
    assert index == Positions.new(Enum.reverse(dots))

    for i <- 0..255 do
      cell = Region.insert({0, []}, <<i>>, 7, 7)
      candidates = Positions.candidates(index, "n", 7, cell)
      assert length(candidates) <= 2
      if i > 0, do: assert(Enum.at(dots, i - 1) in candidates)
    end

    assert Enum.reduce(dots, index, &Positions.delete(&2, &1)) == %{}

    assert Positions.union(
             Positions.new(Enum.take(dots, 126)),
             Positions.new(Enum.drop(dots, 126))
           ) == index
  end

  test "a partial descendant cannot establish complete cell coverage for a remote interval" do
    empty = {0, []}
    t = Region.insert(empty, <<0::9>>, 7, 7)
    broad = Region.insert(empty, <<0::1>>, 7, 7)
    assert Region.union(t, broad) == broad
    assert Region.union(broad, t) == broad
    refute Region.contains?(t, <<1::2>>, 7)
    assert Region.contains?(broad, <<1::2>>, 7)
  end

  test "an invalid large removal hint cannot hide a conflict or remove a concurrent binding" do
    {:ok, w} = Clock.seed("n")
    {:ok, e} = DITCSet.new("n", "k", "1")

    {s, _, cut} =
      Enum.reduce(1..192, {e, w, nil}, fn i, {r, w, c} ->
        {:ok, w, next, _} = DITCSet.put(w, r, DITCSet.blind(r), <<i>>)
        {next, w, if(i == 64, do: DITCSet.context(next), else: c)}
      end)

    {:ok, r, _} = DITCSet.clear(s, cut)
    forged = %{r | removed: MapSet.new(for i <- 2..65, do: {"n", <<>>, i})}
    assert {:ok, ^r} = DITCSet.sync(forged, s)
    assert {:ok, ^r} = DITCSet.sync(s, forged)
    conflict = %{s | live: Map.put(s.live, {"n", <<>>, 65}, "changed")}
    assert {:error, :binding_conflict} = DITCSet.sync(forged, conflict)
  end

  test "a sparse blind branch can supply the joined record without changing its client effect" do
    [small, large] =
      for n <- [512, 1024] do
        {:ok, s, root} = Commit.new("n", "a")
        {s, %{revisions: [r, _]}} = decide(s, "fork", {:fork, root, "a"})

        {s, _, log} =
          Enum.reduce(1..n, {s, r, []}, fn i, {s, r, log} ->
            {s, %{revisions: [r]}} = decide(s, <<"v", i::16>>, {:void, r})
            {:ok, record} = Commit.read(s, @scope)
            c = if rem(i, 2) == 1, do: DITCSet.blind(record), else: DITCSet.context(record)
            id = <<i::16>>
            cmd = {:put, r, c, id, :sparse}
            {s, %{revisions: [r]} = o} = decide(s, id, cmd)
            assert map_size(o.effect.live) == 1
            assert DITCSet.contains?(o.effect, {"n", <<>>, 2 * i})
            if i > 1, do: assert(DITCSet.contains?(o.effect, {"n", <<>>, 2}) == (rem(i, 2) == 0))
            {s, r, [{id, cmd, o} | log]}
          end)

        image = Commit.snapshot(s)
        {:ok, copy} = Commit.restore(copy(image))

        for {id, cmd, o} <- log do
          assert {:ok, ^copy, ^o} = Commit.retry(copy, "a", id, cmd)
        end

        :erlang.external_size(image)
      end

    assert large < 3 * small
  end

  test "decision rechecks an already accounted planned dot, including a removed one" do
    {:ok, s, r} = Commit.new("n", "a")
    {:ok, e} = Commit.read(s, @scope)
    cmd = {:put, r, DITCSet.blind(e), "a", :sparse}
    {:ok, p} = Commit.propose(s, "a", "p", cmd)
    {_, o} = decide(s, "p", cmd)
    {:ok, _, cleared} = DITCSet.clear(o.effect, DITCSet.context(o.effect))
    {:ok, already} = Commit.sync(s, cleared)
    {:ok, next, ^o} = Commit.decide(already, p)
    assert Commit.read(next, @scope) == {:ok, cleared}
    {_, conflict} = decide(s, "q", put_elem(cmd, 3, "b"))
    {:ok, other} = Commit.sync(s, conflict.effect)
    assert {:error, :binding_conflict} = Commit.decide(other, p)
  end

  test "wide scoped histories never alias the origin, empty namespaces or neighboring keys" do
    ns = :binary.copy("n", 257)
    {:ok, e} = DITCSet.new(ns, "k", "1")
    {:ok, root} = Clock.seed(ns)

    {s, _, ds} =
      Enum.reduce(1..162, {e, root, []}, fn i, {s, w, ds} ->
        {:ok, w, s, d} =
          DITCSet.put(
            w,
            s,
            DITCSet.blind(s),
            <<i>>,
            if(rem(i, 2) == 1, do: :exact, else: :sparse)
          )

        {s, w, [d | ds]}
      end)

    even = Enum.take_every(ds, 2) |> Enum.reduce(&merge/2)
    odd = tl(ds) |> Enum.take_every(2) |> Enum.reduce(&merge/2)
    assert merge(even, odd) == s
    assert merge(odd, even) == s
    {:ok, observed, clear} = DITCSet.clear(s, DITCSet.context(odd))
    assert observed.live == even.live
    assert merge(s, clear) == observed
    {:ok, small, _} = DITCSet.clear(odd, DITCSet.context(Enum.at(ds, 1)))
    assert merge(odd, small) == small

    for record <- [s, observed, odd, small] do
      {:ok, bytes} = Codec.encode(record)

      assert {:ok, ^record} =
               Codec.decode(bytes, record.scope, :record, fn ^bytes, _, _ -> :ok end)

      for i <- 1..162 do
        refute DITCSet.contains?(record, {"", <<>>, i})

        assert DITCSet.contains?(record, {ns, <<>>, i}) ==
                 (record in [s, observed] or rem(i, 2) == 1)
      end
    end

    {:ok, state, rev} = Commit.new(ns, "a")
    {state, _} = decide(state, "id", {:put, rev, DITCSet.context(e), "v", :exact})

    for n <- ["", ns <> "z", :local] do
      assert {:error, :indeterminate} = Commit.recover(state, {n, "k", "1"}, "a", "id")
    end
  end

  test "direct prefix receipts retain the exact input and winner without a full record per entry" do
    for namespace <- ["n", :binary.copy("n", 65)] do
      scope = {namespace, "k", "1"}
      {:ok, initial, rev} = Commit.new(namespace, "a")

      {rows, {state, _}} =
        Enum.map_reduce(1..512, {initial, rev}, fn i, {s, r} ->
          {:ok, record} = Commit.read(s, scope)
          id = <<i::16>>
          cmd = {:put, r, DITCSet.context(record), id, :sparse}
          {next, %{revisions: [r]} = o} = decide(s, id, cmd)
          assert o.effect.live == %{{namespace, <<>>, i} => id}
          assert DITCSet.contains?(o.effect, {namespace, <<>>, i})
          refute DITCSet.contains?(o.effect, {namespace, <<>>, i + 1})
          {{id, cmd, o}, {next, r}}
        end)

      image = Commit.snapshot(state)
      assert :erlang.external_size(image) < 100_000
      {:ok, cold} = Commit.restore(copy(image))
      {:ok, r} = Commit.read(cold, scope)

      for {id, cmd, o} <- rows do
        assert {:ok, ^cold, ^o} = Commit.retry(cold, "a", id, copy(cmd))
        assert {:ok, ^cold, ^o} = Commit.recover(cold, scope, "a", id)
        wrong = put_elem(cmd, 2, DITCSet.context(r))
        assert {:error, :request_conflict} = Commit.retry(cold, "a", id, wrong)
      end
    end
  end

  defp merge(a, b) do
    {:ok, r} = DITCSet.sync(a, b)
    r
  end

  defp copy(x), do: :erlang.binary_to_term(:erlang.term_to_binary(x), [:safe])

  defp decide(s, id, cmd) do
    {:ok, p} = Commit.propose(s, "a", id, cmd)
    {:ok, t, o} = Commit.decide(s, p)
    {t, o}
  end

  defp revision(g, i) do
    n = g + i - 1
    {"n", bsr(n * (n + 1), 1) + i - 1}
  end
end
