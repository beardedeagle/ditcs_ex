defmodule DifferentialTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec}

  test "seeded partial delivery with archived wire states" do
    for seed <- 0..3, do: trace(seed, 36)
  end

  @tag :extended
  @tag timeout: 300_000
  test "96 multi-writer campaigns with subdivision, stale contexts and duplicate delivery" do
    case System.get_env("DITC_SEED") do
      nil ->
        for seed <- 0..95, do: trace(seed, 96)

      seed ->
        trace(String.to_integer(seed), String.to_integer(System.get_env("DITC_STEPS", "96")))
    end
  end

  defp trace(seed, steps) do
    :rand.seed(:exsss, {987, seed, 5})
    {:ok, w} = Clock.seed("n")

    replicas =
      for key <- ["x", "y"], i <- 0..2, into: %{} do
        {:ok, s} = D.new("n", key, "i")
        {{key, i}, {s, %Oracle{}}}
      end

    initial = %{
      writers: [{w, MapSet.new()}],
      replicas: replicas,
      packets: [],
      archive: [],
      issued: %{},
      snapshots: []
    }

    result =
      Enum.reduce(1..steps, initial, fn id, state ->
        slot = {Enum.random(["x", "y"]), Enum.random(0..2)}
        actor = :rand.uniform(length(state.writers)) - 1
        choice = :rand.uniform(12)

        try do
          updated = act(state, slot, actor, choice, id)
          for {{key, _}, pair} <- updated.replicas, do: audit(pair, key, updated.issued)

          for {writer, ids} <- updated.writers, {serial, {_, dot, _, _}} <- updated.issued do
            assert Clock.seen?(writer, dot) == MapSet.member?(ids, serial)
          end

          archive(updated, slot, actor)
        rescue
          e ->
            flunk(
              "DITC_SEED=#{seed} DITC_STEPS=#{id} mix test test/differential_test.exs --only extended\n" <>
                "first failing prefix ends with #{inspect({slot, actor, choice})}\n" <>
                Exception.format(:error, e, __STACKTRACE__)
            )
        end
      end)

    for {key, record, model, token} <- result.archive do
      audit({record, model}, key, result.issued)
      check_history(token, key, Oracle.history(model), result.issued)
    end

    for {snapshot, ids} <- result.snapshots, {id, {_, dot, _, _}} <- result.issued do
      assert Clock.seen?(snapshot, dot) == MapSet.member?(ids, id)
    end

    for key <- ["x", "y"], do: converge(result, key)
  rescue
    e -> flunk("seed #{seed}, steps #{steps}\n" <> Exception.format(:error, e, __STACKTRACE__))
  end

  defp act(%{writers: ws} = st, _, i, 1, _) when length(ws) < 7 do
    {w, ids} = Enum.at(ws, i)
    {:ok, a, b} = Clock.fork(w)
    %{st | writers: [{b, ids} | List.replace_at(ws, i, {a, ids})]}
  end

  defp act(%{writers: ws} = st, _, i, 2, _) when length(ws) > 1 do
    {{a, x}, rest} = List.pop_at(ws, i)
    {{b, y}, rest} = List.pop_at(rest, 0)
    {:ok, w} = Clock.join(a, b)
    %{st | writers: [{w, MapSet.union(x, y)} | rest]}
  end

  defp act(%{snapshots: [_ | _]} = st, _, i, 3, _) do
    {peek, past} = Enum.random(st.snapshots)
    {w, ids} = Enum.at(st.writers, i)
    {:ok, w} = Clock.observe(w, peek)
    %{st | writers: List.replace_at(st.writers, i, {w, MapSet.union(ids, past)})}
  end

  defp act(st, {key, _} = slot, i, choice, id) do
    {s, model} = Map.fetch!(st.replicas, slot)
    packets = for {^key, p} <- st.packets, do: p
    reads = for {^key, _, m, t} <- st.archive, do: {t, Oracle.history(m)}

    {token, context} =
      Enum.random([{D.blind(s), MapSet.new()}, {D.context(s), Oracle.history(model)} | reads])

    cond do
      choice in [4, 5] and packets != [] ->
        save(st, slot, merge({s, model}, Enum.random(packets)))

      choice == 6 ->
        save(st, slot, merge({s, model}, Map.fetch!(st.replicas, {key, Enum.random(0..2)})))

      choice in [7, 8] ->
        {:ok, next, delta} = D.clear(s, token)
        effect = Oracle.clear(context)
        deliver(st, slot, next, delta, model, effect)

      true ->
        {w, ids} = Enum.at(st.writers, i)
        value = <<rem(id, 3)>>
        mode = Enum.random([:exact, :sparse])
        {:ok, next, record, delta} = D.put(w, s, token, value, mode)
        [dot] = Map.keys(elem(D.get(delta), 0))
        assert {:ok, ^next, ^dot, ranges} = Clock.event(w)
        verify_step(w, next, dot, ranges, st.issued)
        issued = Map.put(st.issued, id, {key, dot, value, ranges})
        writers = List.replace_at(st.writers, i, {next, MapSet.put(ids, id)})

        deliver(
          %{st | writers: writers, issued: issued},
          slot,
          record,
          delta,
          model,
          Oracle.write(id, context)
        )
    end
  end

  defp verify_step(w, next, {_, x, h} = dot, [{first, _, h} | _] = ranges, issued) do
    expected = Oracle.footprint(w.id, w.tree, next.tree)
    assert Enum.sort(ranges) == Enum.sort(expected)
    [{left, _, height} | _] = expected
    assert dot == {"n", Oracle.point(left), height}
    assert Clock.height(w, x) < h
    assert Clock.height(next, x) == h
    assert <<x::bitstring, 0::size(bit_size(first) - bit_size(x))>> == first

    for {path, lo, hi} <- ranges do
      assert Clock.owns?(w, path)
      assert Clock.height(w, path) == lo - 1
      assert Clock.height(next, path) == hi
      assert lo <= hi and first <= path

      disjoint_from_prior!(issued, dot, path, lo)
    end
  end

  defp disjoint_from_prior!(issued, dot, path, lo) do
    for {_, {_, previous, _, footprint}} <- issued do
      refute previous == dot
      for {other, a, b} <- footprint, overlap?(path, other), do: assert(b < lo and a <= b)
    end
  end

  defp overlap?(path, other) do
    width = min(bit_size(path), bit_size(other))
    <<p::bitstring-size(^width), _::bitstring>> = path
    <<q::bitstring-size(^width), _::bitstring>> = other
    p == q
  end

  defp deliver(st, {key, _} = slot, s, delta, model, effect) do
    packet = {roundtrip(delta, :delta), effect}
    audit(packet, key, st.issued)
    save(%{st | packets: [{key, packet} | st.packets]}, slot, {s, Oracle.merge(model, effect)})
  end

  defp save(st, slot, pair), do: %{st | replicas: Map.put(st.replicas, slot, pair)}

  defp archive(st, {key, _} = slot, i) do
    {s, m} = Map.fetch!(st.replicas, slot)
    {w, ids} = Enum.at(st.writers, rem(i, length(st.writers)))
    saved = {key, roundtrip(s, :record), m, roundtrip(D.context(s), :token)}
    %{st | archive: [saved | st.archive], snapshots: [{Clock.peek(w), ids} | st.snapshots]}
  end

  defp roundtrip(term, use) do
    {:ok, bytes} = Codec.encode(term)
    assert {:ok, decoded} = Codec.decode(bytes, term.scope, use, fn ^bytes, _, ^use -> :ok end)
    assert decoded == term
    decoded
  end

  defp audit({s, o}, key, issued) do
    {live, t} = D.get(s)

    expected =
      Map.new(Oracle.live(o), fn id ->
        {^key, dot, value, _} = Map.fetch!(issued, id)
        {dot, value}
      end)

    assert live == expected
    check_history(s, key, Oracle.history(o), issued)
    check_history(t, key, Oracle.history(o), issued)
  end

  defp check_history(object, key, ids, issued) do
    for {id, {^key, dot, _, _}} <- issued do
      assert D.contains?(object, dot) == MapSet.member?(ids, id)
    end
  end

  defp merge({a, x}, {b, y}) do
    {:ok, merged} = D.sync(a, b)
    {merged, Oracle.merge(x, y)}
  end

  defp converge(st, key) do
    [a, b, c] = for i <- 0..2, do: Map.fetch!(st.replicas, {key, i})
    assert merge(a, a) == a
    assert merge(a, b) == merge(b, a)
    assert merge(a, merge(b, c)) == merge(merge(a, b), c)
    packets = for {^key, p} <- st.packets, do: p
    all = Enum.reduce(packets, %Oracle{}, fn {_, o}, acc -> Oracle.merge(o, acc) end)

    for slot <- [a, b, c] do
      {s, _} = Enum.reduce(Enum.shuffle(packets ++ packets), slot, &merge/2)
      audit({s, all}, key, st.issued)
    end
  end

  test "section 25 all cleared subsets are distinguishable by replay" do
    {:ok, w} = Clock.seed("n")
    {:ok, s} = D.new("n", "x", "i")

    {packets, _} =
      Enum.map_reduce(0..4, w, fn i, w ->
        {:ok, w, _, delta} = D.put(w, s, D.blind(s), <<i>>, :sparse)
        {delta, w}
      end)

    for mask <- 0..31 do
      selected =
        for {d, i} <- Enum.with_index(packets), Bitwise.band(mask, Bitwise.bsl(1, i)) != 0, do: d

      seen =
        Enum.reduce(selected, s, fn d, s ->
          {:ok, s} = D.sync(d, s)
          s
        end)

      {:ok, cleared, _} = D.clear(seen, D.context(seen))

      for d <- packets do
        {:ok, replayed} = D.sync(cleared, d)
        removed = elem(D.get(replayed), 0) == %{}
        assert removed == d in selected
      end
    end
  end
end
