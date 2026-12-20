Code.require_file("memory.exs", __DIR__)

defmodule Boundary do
  @moduledoc false
  alias DITCSet, as: D

  def run(round) do
    IO.puts("left,right,operation,median_us,p95_us,reds,batch_us,no_gc_us")
    {:ok, empty} = D.new("n", "k", "1")
    {:ok, root} = D.Clock.seed("n")

    packets =
      for mode <- [:exact, :sparse], into: %{} do
        {list, _} =
          Enum.map_reduce(1..105, root, fn _, w ->
            {:ok, next, _, delta} = D.put(w, empty, D.blind(empty), "x", mode)
            {delta, next}
          end)

        {mode, list}
      end

    pairs =
      for i <- 30..35, pair <- [{i, i}, {32, i}, {i, 32}, {i, 65 - i}, {1, i}, {i, 1}], do: pair

    order = if rem(round, 2) == 0, do: Enum.reverse(pairs), else: pairs

    for {n, m} <- Enum.uniq(order) do
      left = record(packets.exact, empty, 0, n)
      right = record(packets.exact, empty, 35, m)
      other = record(packets.exact, empty, 0, m)
      sparse = record(packets.sparse, empty, 35, m)
      gaps = record(Enum.take_every(Enum.drop(packets.sparse, 35), 2), empty, 0, m)
      {:ok, cleared, _} = D.clear(right, D.context(right))
      {:ok, removed, _} = D.clear(other, D.context(other))
      {a, _} = D.get(left)
      {b, _} = D.get(right)

      if n == 32 and m in [32, 33] do
        IO.puts(:stderr, "#{m} dot keys: #{:erts_internal.term_type(b)}")
      end

      keys = Map.keys(a)
      entries = Map.to_list(b)

      jobs = [
        disjoint: fn -> D.sync(left, right) end,
        mixed: fn -> D.sync(left, sparse) end,
        mixed_gaps: fn -> D.sync(left, gaps) end,
        common: fn -> D.sync(left, other) end,
        cleared: fn -> D.sync(left, cleared) end,
        removed: fn -> D.sync(left, removed) end,
        misses: fn -> Enum.count(keys, &Map.has_key?(b, &1)) end,
        cloud: fn -> Enum.count(keys, &D.contains?(right, &1)) end,
        filter: fn -> Map.filter(b, fn _ -> true end) end,
        rebuild: fn -> Map.new(entries) end,
        rebuild_merge: fn -> Map.new(Map.to_list(a) ++ Map.to_list(b)) end,
        merge: fn -> Map.merge(a, b) end
      ]

      {x, y} = Enum.split(jobs, rem(div(round - 1, 2) * div(length(jobs), 2), length(jobs)))
      for {label, job} <- y ++ x, do: measure(n, m, label, job)
    end
  end

  defp record(list, empty, start, size) do
    Enum.reduce(Enum.slice(list, start, size), empty, fn d, s ->
      {:ok, next} = D.sync(s, d)
      next
    end)
  end

  defp batch(job, count) do
    t = System.monotonic_time(:nanosecond)
    Enum.each(1..count, fn _ -> job.() end)
    (System.monotonic_time(:nanosecond) - t) / (count * 1000)
  end

  defp measure(n, m, label, job) do
    batch(job, 25)
    times = Enum.sort(for _ <- 1..101, do: batch(job, 1))
    {:reductions, start} = Process.info(self(), :reductions)
    batch(job, 100)
    {:reductions, final} = Process.info(self(), :reductions)
    regular = batches(job)
    large = BenchMemory.isolate(fn -> batches(job) end, 2_000_000)

    IO.puts(
      Enum.join(
        [
          n,
          m,
          label,
          Enum.at(times, 50),
          Enum.at(times, 95),
          (final - start) / 100,
          regular,
          large
        ],
        ","
      )
    )
  end

  defp batches(job), do: Enum.at(Enum.sort(for _ <- 1..7, do: batch(job, 51)), 3)
end

Boundary.run(String.to_integer(List.first(System.argv(), "1")))
