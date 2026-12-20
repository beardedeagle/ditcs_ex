Code.require_file("memory.exs", __DIR__)

defmodule HistoryCost do
  @moduledoc false
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec, Commit}
  @scope {"n", "k", "1"}
  @sizes [128, 256, 512, 1024, 2048]
  @patterns [
    :exact,
    :exact_two_keys,
    :exact_clear,
    :exact_resolve,
    :sparse,
    :sparse_two_keys,
    :mixed
  ]

  # Change the order of independent cases, never the issuance sequence.
  defp order(cases, bit) do
    round = System.argv() |> Enum.at(1, "1") |> String.to_integer()
    if Bitwise.band(round - 1, bit) == 0, do: cases, else: Enum.reverse(cases)
  end

  def run(which) do
    IO.puts(
      "case,n,operation,position,samples,median_us,p95_us,reds,allocated_words,shared_words,flat_words,bytes"
    )

    case which do
      "space" -> Enum.each(order(@patterns, 1), &ledger(&1, :space))
      "cold" -> ledger(:exact, :cold)
      "history" -> Enum.each(order([:sparse, :mixed, :reverse_mixed], 1), &fragmented/1)
      "removals" -> Enum.each(order([:exact, :sparse, :mixed], 1), &removals/1)
    end
  end

  defp ledger(pattern, study) do
    {:ok, s, rev} = Commit.new("n", "a")
    limit = if study == :cold, do: 1024, else: List.last(@sizes)

    Enum.reduce(1..limit, {s, rev, %{}}, fn i, {s, rev, saved} ->
      {scope, command} = command(s, rev, i, pattern)
      id = <<i::32>>
      {:ok, next, receipt} = issue(s, id, command)

      reads =
        if i in [1, 64, 128, 256, 512, 769, 1023, 1024],
          do: Map.put(saved, i, {scope, id, command, receipt}),
          else: saved

      if study == :space and i in @sizes,
        do: snapshot(pattern, i, next, Map.fetch!(reads, div(i, 2)))

      if study == :cold and i == limit, do: retry(next, reads)
      {next, List.first(receipt.revisions, rev), reads}
    end)
  end

  defp command(s, rev, i, pattern) do
    even = rem(i, 2) == 0
    second = even and pattern in [:exact_two_keys, :sparse_two_keys]
    scope = if second, do: {"n", "j", "1"}, else: @scope
    {:ok, r} = Commit.read(s, scope)

    mode = ledger_mode(pattern, even)

    cmd =
      cond do
        pattern == :exact_clear and even -> {:clear, D.context(r)}
        pattern == :exact_resolve and not even -> {:put, rev, D.blind(r), "x", mode}
        true -> {:put, rev, D.context(r), "x", mode}
      end

    {scope, cmd}
  end

  defp ledger_mode(:mixed, true), do: :sparse
  defp ledger_mode(pattern, _) when pattern in [:sparse, :sparse_two_keys], do: :sparse
  defp ledger_mode(_, _), do: :exact

  defp issue(s, id, cmd) do
    {:ok, p} = Commit.propose(s, "a", id, cmd)
    Commit.decide(s, p)
  end

  defp snapshot(pattern, n, state, {scope, id, cmd, o}) do
    # Only trusted, same-build snapshots, never network input.
    bytes = :erlang.term_to_binary(state)
    restore = fn -> :erlang.binary_to_term(bytes, [:safe]) end
    restored = restore.()
    ^state = restored
    ^n = map_size(restored.requests)
    recovery = fn -> Commit.recover(restored, scope, "a", id) end
    {:ok, ^restored, ^o} = recovery.()
    {:ok, ^restored, ^o} = issue(restored, id, cmd)
    measure([pattern, n, :restore, n], restore, 21, state, byte_size(bytes))
    measure([pattern, n, :recover, div(n, 2)], recovery, 101)
  end

  defp retry(state, saved) do
    {:ok, _, _} = Commit.recover(state, @scope, "a", <<1::32>>)
    restored = :erlang.binary_to_term(:erlang.term_to_binary(state), [:safe])

    for {kind, s} <-
          order([warm: state, restored: restored, no_heads: %{restored | heads: %{}}], 1),
        {i, {scope, id, cmd, o}} <- Enum.sort(saved) do
      {:ok, b} = Codec.encode(elem(cmd, 2))
      {:ok, copy} = Codec.decode(b, scope, :token, fn ^b, ^scope, :token -> :ok end)
      detached = put_elem(cmd, 2, copy)

      jobs = [
        recover: fn -> Commit.recover(s, scope, "a", id) end,
        original: fn -> issue(s, id, cmd) end,
        detached: fn -> issue(s, id, detached) end
      ]

      for {op, job} <- order(jobs, 2) do
        {:ok, ^s, ^o} = job.()
        measure([kind, 1024, op, i], job, 101)
      end
    end
  end

  defp mode(:mixed, i) when rem(i, 2) == 1, do: :exact
  defp mode(:reverse_mixed, i) when rem(i, 2) == 0, do: :exact
  defp mode(:exact, _), do: :exact
  defp mode(_, _), do: :sparse

  defp sequence(layout, n) do
    {:ok, w} = Clock.seed("n")
    {:ok, r} = D.new("n", "k", "1")

    Enum.reduce(1..n, {w, r}, fn i, {owner, r} ->
      {:ok, next, _, _} = Clock.event(owner)
      {:ok, w, result, _} = D.put(next, r, D.context(r), "x", mode(layout, i))
      {w, result}
    end)
  end

  defp fragmented(layout) do
    for n <- order(@sizes, 2) do
      job = fn -> sequence(layout, n) end
      {w, r} = job.()
      {live, c} = D.get(r)
      true = live == %{{"n", <<>>, 2 * n} => "x"}
      for h <- 1..(2 * n), do: true = D.contains?(c, {"n", <<>>, h}) == (rem(h, 2) == 0)
      {:ok, w, dot, _} = Clock.event(w)
      false = D.contains?(r, dot)
      append = fn -> D.put(w, r, c, "x", mode(layout, n + 1)) end
      {:ok, _, out, delta} = append.()
      ^out = delta
      true = elem(D.get(out), 0) == %{{"n", <<>>, 2 * n + 2} => "x"}
      {:ok, packet} = Codec.encode(r)
      {:ok, ^r} = Codec.decode(packet, @scope, :record, fn ^packet, @scope, :record -> :ok end)
      measure([layout, n, :sequence, n], job, 21)
      measure([layout, n, :append, n + 1], append, 101)
      measure([layout, n, :encode, n], fn -> Codec.encode(r) end, 101, r, byte_size(packet))
    end
  end

  defp removals(layout) do
    {:ok, w} = Clock.seed("n")
    {:ok, empty} = D.new("n", "k", "1")

    {packets, _} =
      Enum.map_reduce(1..1024, w, fn i, w ->
        {:ok, w, _, d} = D.put(w, empty, D.blind(empty), "x", mode(layout, i))
        {d, w}
      end)

    {odds, evens} =
      Enum.split_with(packets, fn d ->
        [{_, _, h}] = Map.keys(elem(D.get(d), 0))
        rem(h, 2) == 1
      end)

    a = merge_all(odds)
    b = merge_all(evens)

    for count <- order([0, 1, 4, 5, 64, 512], 2) do
      left = clear(a, odds, count, empty)
      right = clear(b, evens, count, empty)
      {:ok, left} = D.sync(left, hd(evens))
      {:ok, right} = D.sync(right, hd(odds))
      job = fn -> D.sync(left, right) end
      {:ok, out} = job.()
      {live, c} = D.get(out)

      for h <- 1..1024 do
        true = D.contains?(c, {"n", <<>>, h})
        true = Map.has_key?(live, {"n", <<>>, h}) == h > 2 * count
      end

      measure([layout, 1024, :overlap, count], job, 101, out)
    end
  end

  defp clear(s, packets, n, empty) do
    c = if n == 0, do: empty, else: merge_all(Enum.take(packets, n))
    {:ok, less, _} = D.clear(s, D.context(c))
    less
  end

  defp merge_all(packets),
    do:
      Enum.reduce(packets, fn d, s ->
        {:ok, m} = D.sync(d, s)
        m
      end)

  defp measure(key, job, count, term \\ nil, bytes \\ "") do
    for _ <- 1..min(25, div(count, 3)), do: job.()

    {times, reds} =
      Enum.unzip(
        for _ <- 1..count do
          {:reductions, r0} = Process.info(self(), :reductions)
          t = System.monotonic_time(:nanosecond)
          job.()
          ns = System.monotonic_time(:nanosecond) - t
          {:reductions, r1} = Process.info(self(), :reductions)
          {ns / 1000, r1 - r0}
        end
      )

    ordered = Enum.sort(times)
    p95 = Enum.at(ordered, ceil(count * 0.95) - 1)

    {shared, flat} =
      if term, do: {:erts_debug.size_shared(term), :erts_debug.flat_size(term)}, else: {"", ""}

    row =
      key ++
        [
          count,
          Enum.at(ordered, div(count, 2)),
          p95,
          Enum.at(Enum.sort(reds), div(count, 2)),
          BenchMemory.allocation(job),
          shared,
          flat,
          bytes
        ]

    IO.puts(Enum.join(row, ","))
  end
end

HistoryCost.run(List.first(System.argv(), "space"))
