Code.require_file("memory.exs", __DIR__)

defmodule Costs do
  @moduledoc false
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec, Commit}
  @scope {"n", "k", "1"}

  def run(round) do
    IO.puts(
      "mode,operation,n,median_us,p95_us,reds,allocated_words,shared_words,flat_words,bytes"
    )

    modes = if rem(round, 2) == 1, do: [:exact, :sparse], else: [:sparse, :exact]

    for mode <- modes do
      exchange(mode)
      snapshots(mode, 2048, [128, 256, 512, 1024, 2048])
    end

    controls(round)
  end

  # Measure the same v2 packet and local snapshot without inheriting
  # different heap states from the preceding exact and sparse workloads.
  defp controls(round) do
    {:ok, w} = Clock.seed("n")
    {:ok, empty} = D.new("n", "k", "1")

    writer =
      Enum.reduce(1..256, w, fn _, w ->
        {:ok, next, _, _} = Clock.event(w)
        next
      end)

    fine = fine_record(writer, empty, :sparse)
    {:ok, data} = Codec.encode(fine)
    1160 = byte_size(data)
    verify = fn ^data, @scope, :record -> :ok end
    decode = fn -> Codec.decode(data, @scope, :record, verify) end
    {:ok, ^fine} = decode.()

    {state, _} = snapshots(:sparse, 256, [])
    bin = :erlang.term_to_binary(state)
    restore = fn -> :erlang.binary_to_term(bin, [:safe]) end
    ^state = restore.()
    jobs = [{"decode_fine", 64, decode}, {"restore", 256, restore}]

    for {label, n, job} <- if(rem(div(round - 1, 2), 2) == 1, do: Enum.reverse(jobs), else: jobs),
        {kind, heap} <- [fresh: nil, no_gc: 16_000_000] do
      {median, p95, reds} = BenchMemory.isolate(fn -> samples(job, 201) end, heap)
      report([:sparse, "#{label}_#{kind}", n, median, p95, reds, "", "", "", ""])
    end
  end

  defp split(w, 0), do: [w]

  defp split(w, n) do
    {:ok, a, b} = Clock.fork(w)
    split(a, n - 1) ++ split(b, n - 1)
  end

  defp exchange(mode) do
    {:ok, w} = Clock.seed("n")
    {:ok, empty} = D.new("n", "k", "1")
    token = D.blind(empty)

    {writer, coarse} =
      Enum.reduce(1..128, {w, empty}, fn _, {w, r} ->
        {:ok, w, _, _} = Clock.event(w)
        {:ok, w, next, _} = D.put(w, r, token, "x", mode)
        {w, next}
      end)

    fine = fine_record(writer, empty, mode)

    join = fn -> D.sync(coarse, fine) end
    {:ok, merged} = join.()
    true = merged.live == Map.merge(coarse.live, fine.live)
    192 = map_size(merged.live)
    {:ok, cleared, _} = D.clear(merged, D.context(merged))
    measure(mode, "exchange", 192, join)
    measure(mode, "union", 192, fn -> D.combine(D.context(coarse), D.context(fine)) end)

    measure(mode, "probes", 192, fn ->
      Enum.count(fine.live, fn {d, _} -> D.contains?(coarse, d) end)
    end)

    for {label, obj} <- [
          coarse: coarse,
          fine: fine,
          merged: merged,
          token: D.context(merged),
          cleared: cleared
        ] do
      wire(mode, label, obj)
    end

    {:ok, large} = D.sync(empty, coarse)
    measure(mode, "stale", 128, fn -> D.put(writer, large, token, "x", mode) end)

    measure(mode, "ingest", 128, fn ->
      Enum.reduce(1..128, {w, empty}, fn _, {cur, acc} ->
        {:ok, cur, _, _} = Clock.event(cur)
        {:ok, cur, acc, _} = D.put(cur, acc, token, "x", mode)
        {cur, acc}
      end)
    end)
  end

  defp fine_record(writer, empty, mode) do
    token = D.blind(empty)

    Enum.reduce(Enum.take_every(split(writer, 7), 2), empty, fn w, r ->
      {:ok, _, next, _} = D.put(w, r, token, "x", mode)
      next
    end)
  end

  defp wire(mode, label, obj) do
    purpose = if label == :token, do: :token, else: :record
    encode = fn -> Codec.encode(obj) end
    result = encode.()

    bytes =
      case result do
        {:ok, bin} -> byte_size(bin)
        {:error, :limit} -> "limit"
      end

    measure(mode, "encode_#{label}", 192, encode, obj, bytes)

    if is_integer(bytes) do
      {:ok, data} = result

      verify = fn ^data, @scope, ^purpose -> :ok end
      decode = fn -> Codec.decode(data, @scope, purpose, verify) end

      {:ok, ^obj} = decode.()
      measure(mode, "decode_#{label}", 192, decode)
    end
  end

  defp snapshots(mode, count, checkpoints) do
    {:ok, s, root} = Commit.new("n", "a")

    Enum.reduce(1..count, {s, root}, fn i, {s, rev} ->
      {:ok, r} = Commit.read(s, @scope)
      cmd = {:put, rev, D.context(r), "x", mode}
      id = <<i::32>>
      put = fn -> decide(s, id, cmd) end
      {:ok, next, %{revisions: [new]} = receipt} = put.()

      if i in checkpoints do
        checkpoint(mode, i, next, id, receipt)
        measure(mode, "put", i, put)
        steps(mode, i, s, id, cmd, r)
      end

      {next, new}
    end)
  end

  defp steps(mode, i, s, id, cmd, r) do
    measure(mode, "stage_put", i, fn -> Commit.propose(s, "a", id, cmd) end)
    measure(mode, "clear", i, fn -> decide(s, id, {:clear, D.context(r)}) end)
    measure(mode, "stage_clear", i, fn -> Commit.propose(s, "a", id, {:clear, D.context(r)}) end)
  end

  defp decide(s, id, cmd) do
    {:ok, p} = Commit.propose(s, "a", id, cmd)
    Commit.decide(s, p)
  end

  defp checkpoint(mode, i, s, id, receipt) do
    ^i = map_size(s.requests)
    {:ok, r} = Commit.read(s, @scope)
    1 = map_size(r.live)
    bin = :erlang.term_to_binary(s)
    {us, restored} = :timer.tc(fn -> :erlang.binary_to_term(bin, [:safe]) end)
    true = restored == s

    report([
      mode,
      "restore",
      i,
      us,
      "",
      "",
      "",
      :erts_debug.size(s),
      :erts_debug.flat_size(s),
      byte_size(bin)
    ])

    replay = fn -> Commit.recover(s, @scope, "a", id) end
    {:ok, ^s, ^receipt} = replay.()
    measure(mode, "replay", i, replay)
    measure(mode, "older", i, fn -> Commit.recover(s, @scope, "a", <<div(i, 2)::32>>) end)
  end

  defp measure(mode, label, n, job, retained \\ nil, bytes \\ "") do
    {median, p95, reds} = samples(job, 101)

    report([
      mode,
      label,
      n,
      median,
      p95,
      reds,
      BenchMemory.allocation(job),
      :erts_debug.size(retained),
      :erts_debug.flat_size(retained),
      bytes
    ])
  end

  defp samples(job, count) do
    for _ <- 1..25, do: job.()

    {times, reds} =
      Enum.unzip(
        for _ <- 1..count do
          {:reductions, before} = Process.info(self(), :reductions)
          start = System.monotonic_time(:nanosecond)
          job.()
          elapsed = System.monotonic_time(:nanosecond) - start
          {:reductions, after_r} = Process.info(self(), :reductions)
          {elapsed / 1000, after_r - before}
        end
      )

    sorted = Enum.sort(times)

    mid = div(count, 2)
    {Enum.at(sorted, mid), Enum.at(sorted, ceil(count * 0.95) - 1), Enum.at(Enum.sort(reds), mid)}
  end

  defp report(row), do: IO.puts(Enum.join(row, ","))
end

Costs.run(String.to_integer(List.first(System.argv(), "1")))
