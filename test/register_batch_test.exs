defmodule DITCSet.RegisterBatchTest do
  use ExUnit.Case, async: false

  alias DITCSet.{Clock, Codec, Positions}

  defp join(a, b) do
    {:ok, record} = DITCSet.sync(a, b)
    record
  end

  defp fold(packets, initial), do: Enum.reduce(packets, initial, &join/2)

  defp clear(record) do
    {:ok, _, delta} = DITCSet.clear(record, DITCSet.context(record))
    delta
  end

  defp workload(mode, n, width) do
    ns = :binary.copy("n", 65)
    {:ok, root} = Clock.seed(ns)
    {:ok, left, _} = Clock.fork(root)
    {:ok, initial} = DITCSet.new(ns, "k", "i")

    {packets, {_, all}} =
      Enum.map_reduce(1..n, {left, initial}, fn i, {writer, record} ->
        kind = if mode == :mixed, do: elem({:sparse, :exact, :sparse}, rem(i, 3)), else: mode

        {:ok, next, next_record, packet} =
          DITCSet.put(writer, record, DITCSet.blind(initial), <<i::32>>, kind)

        {packet, {next, next_record}}
      end)

    groups = packets |> Enum.chunk_every(width) |> Enum.map(&fold(&1, initial))
    clears = Enum.map(groups, &clear/1)
    observe = fn -> fold(groups, initial) end
    remove = fn -> fold(clears, all) end
    assert observe.() == all
    assert remove.() == clear(all)
    {measure(observe), measure(remove)}
  end

  defp measure(f) do
    :erlang.garbage_collect()
    {:reductions, lo} = Process.info(self(), :reductions)
    f.()
    {:reductions, hi} = Process.info(self(), :reductions)
    hi - lo
  end

  test "bounded packet streams avoid repeated scans and removal reconstruction" do
    for mode <- [:exact, :sparse, :mixed], width <- [2, 8, 9] do
      {add, remove} = workload(mode, 256, width)
      {add4, remove4} = workload(mode, 1024, width)
      assert add4 < 9 * add, inspect({mode, width, add, add4})
      assert remove4 < 9 * remove, inspect({mode, width, remove, remove4})
    end
  end

  test "disconnected clears remove only observed values and never revive them" do
    {:ok, root} = Clock.seed("n")
    {:ok, initial} = DITCSet.new("n", "k", "i")

    owners =
      Enum.reduce(1..4, [root], fn _, owners ->
        Enum.flat_map(owners, fn writer ->
          {:ok, left, right} = Clock.fork(writer)
          [left, right]
        end)
      end)

    packets =
      Enum.flat_map(owners, fn writer ->
        {writes, _} =
          Enum.map_reduce(1..16, writer, fn i, w ->
            {:ok, next, _, packet} =
              DITCSet.put(w, initial, DITCSet.blind(initial), <<i>>, :sparse)

            {packet, next}
          end)

        writes
      end)

    full = fold(packets, initial)
    chosen = packets |> Enum.slice(0..1) |> Kernel.++(Enum.slice(packets, 144..146))
    batch = fold(chosen, initial)
    expected = Map.drop(full.live, Map.keys(batch.live))
    removed = clear(batch)
    assert is_list(Positions.bounded(full.positions, "n", removed.history.region, 64))

    for result <- [join(full, removed), join(removed, full)] do
      assert result.live == expected
      assert join(result, batch) == result
      assert join(result, full) == result
      {:ok, bytes} = Codec.encode(result)

      assert {:ok, ^result} =
               Codec.decode(bytes, result.scope, :record, fn ^bytes, _, :record -> :ok end)
    end
  end

  test "the probe budget is charged before expanding a span" do
    height = Integer.pow(2, 768)
    assert :broad = Positions.bounded(%{}, "n", {height, []}, 64)
    assert :broad = Positions.bounded(%{}, "n", {0, [{height, 2 * height}]}, 64)
    region = {{0, [{height, height + 1}]}, {0, []}}
    assert :broad = Positions.bounded(%{}, "n", region, 3)
    assert [{"n", <<>>, next}, {"n", <<>>, ^height}] = Positions.bounded(%{}, "n", region, 4)
    assert next == height + 1
  end

  test "exact clears derive sorted removals from the complete cloud, even with a stale hint" do
    {:ok, writer} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "i")

    {packets, _} =
      Enum.map_reduce(1..128, writer, fn i, w ->
        {:ok, next, _, packet} = DITCSet.put(w, empty, DITCSet.blind(empty), <<i>>, :exact)
        {packet, next}
      end)

    full = fold(packets, empty)

    for count <- [1, 2, 32, 33], keep <- [0, 1] do
      observed = packets |> Enum.take(count) |> fold(empty)
      extra = packets |> Enum.take(-keep) |> fold(empty)
      packet = join(clear(observed), extra)
      stale = %{packet | removed: [hd(Map.keys(List.last(packets).live))]}
      expected = Map.drop(full.live, Map.keys(observed.live))

      for result <- [join(full, stale), join(stale, full)] do
        assert result.live == expected
        assert DITCSet.context(result) == DITCSet.context(full)
        assert join(result, observed) == result
        assert {:ok, bytes} = Codec.encode(result)
        assert {:ok, ^result} = Codec.decode(bytes, result.scope, :record, fn _, _, _ -> :ok end)
      end
    end
  end
end
