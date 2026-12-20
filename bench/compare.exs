defmodule Compare do
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec}

  @warmup 25
  @samples 201

  def run do
    {:ok, w} = Clock.seed("n")
    {:ok, s} = D.new("n", "workers", "1")
    blind = D.blind(s)
    {:ok, l, r} = Clock.fork(w)

    {:ok, l, _, delayed} = D.put(l, s, blind, "delayed")

    left =
      Enum.reduce(2..65_536, l, fn _, writer ->
        {:ok, next, _, _} = Clock.event(writer)
        next
      end)

    {:ok, jump} = Clock.join(left, r)
    {:ok, _, {"n", <<1::1>>, 65_536}, [{<<1::1>>, 1, 65_536}]} = Clock.event(jump)

    {deep, held} =
      Enum.reduce(1..96, {w, []}, fn _, {w, held} ->
        {:ok, l, r} = Clock.fork(w)
        {r, [l | held]}
      end)

    true = length(held) == 96

    IO.puts(
      "Elixir #{System.version()}, OTP #{System.otp_release()}, #{:erlang.system_info(:system_architecture)}"
    )

    IO.puts("#{@warmup} warm-ups, #{@samples} samples per row")
    IO.puts("| Operation | Mode | Median µs | p95 µs | Median reductions | Record B | Token B |")
    IO.puts("|---|---|---:|---:|---:|---:|---:|")

    exact = inputs(w, s, :exact)
    sparse = inputs(w, s, :sparse)

    run = String.to_integer(List.first(System.argv(), "1"))

    cases = [
      {"PUT root", :root, fn _, mode -> write(w, s, blind, mode) end},
      {"PUT depth 96", :deep, fn _, mode -> write(deep, s, blind, mode) end},
      {"PUT jump 65536", :jump, fn _, mode -> write(jump, s, blind, mode) end},
      {"32 fork/join pairs + PUT", :root,
       fn _, mode ->
         writer =
           Enum.reduce(1..32, w, fn _, writer ->
             {:ok, a, b} = Clock.fork(writer)
             {:ok, next} = Clock.join(a, b)
             next
           end)

         write(writer, s, blind, mode)
       end},
      {"PUT after 128 siblings", :append, fn i, mode -> write(i.writer, i.full, blind, mode) end},
      {"Resolve 128 siblings", :resolve,
       fn i, mode -> write(i.writer, i.full, D.context(i.full), mode) end},
      {"Clear 128 siblings", :clear, fn i, _ -> clear(i.full) end},
      {"Fill 64 alternating holes", :full, fn i, _ -> sync(i.even, i.odd) end},
      {"Clear 64 alternating dots", :even, fn i, _ -> clear(i.even) end},
      {"Deliver first after 127", :full, fn i, _ -> sync(i.late, i.first) end},
      {"Replay first after clear", :clear, fn i, _ -> sync(i.cleared, i.first) end}
    ]

    {first, last} = Enum.split(cases, rem(div(run - 1, 2) * div(length(cases), 2), length(cases)))

    for {label, kind, f} <- last ++ first do
      jobs = [exact: fn -> f.(exact, :exact) end, sparse: fn -> f.(sparse, :sparse) end]
      expected = expected(kind, s, w, deep, held, jump, delayed, exact.writer)

      ordered = if rem(run, 2) == 0, do: Enum.reverse(jobs), else: jobs

      for {mode, job} <- ordered do
        validate(job.(), expected)
        report(label, mode, job)
      end
    end
  end

  defp expected(:deep, s, _, deep, held, _, _, _) do
    {:ok, _, _, late} = D.put(hd(held), s, D.blind(s), "late")
    single(deep, s, {"n", <<-1::96>>, 1}, late)
  end

  defp expected(:jump, s, _, _, _, jump, late, _) do
    single(jump, s, {"n", <<1::1>>, 65_536}, late)
  end

  defp expected(:root, s, w, _, _, _, _, _), do: single(w, s, {"n", <<>>, 1}, nil)

  defp expected(kind, s, _, _, _, _, _, writer) do
    {last, writer} =
      if kind in [:append, :resolve] do
        {:ok, w, _, _} = D.put(writer, s, D.blind(s), "v")
        {129, w}
      else
        {128, writer}
      end

    {future, _} = issue(writer, s)
    known = for h <- 1..last, kind != :even or rem(h, 2) == 0, do: {"n", <<>>, h}

    live =
      case kind do
        :resolve -> [List.last(known)]
        cleared when cleared in [:clear, :even] -> []
        _ -> known
      end

    absent = for h <- 1..last, kind == :even and rem(h, 2) == 1, do: {"n", <<>>, h}
    {live, known, [future | absent]}
  end

  defp single(w, s, dot, late) do
    {^dot, next} = issue(w, s)
    {future, _} = issue(next, s)
    {[dot], [dot], [future | if(late, do: Map.keys(elem(D.get(late), 0)), else: [])]}
  end

  defp issue(w, s) do
    {:ok, next, _, packet} = D.put(w, s, D.blind(s), "v")
    [dot] = Map.keys(elem(D.get(packet), 0))
    {dot, next}
  end

  defp validate(state, {live, known, absent}) do
    {bindings, token} = D.get(state)
    true = bindings == Map.new(live, &{&1, "v"})

    for object <- [state, token] do
      for dot <- known, do: true = D.contains?(object, dot)
      for dot <- absent, do: false = D.contains?(object, dot)
    end
  end

  defp inputs(w, s, mode) do
    {packets, writer} =
      Enum.map_reduce(1..128, w, fn _, w ->
        {:ok, w, _, delta} = D.put(w, s, D.blind(s), "v", mode)
        {delta, w}
      end)

    full = Enum.reduce(packets, s, &sync/2)

    {odd, even} =
      packets |> Enum.with_index(1) |> Enum.split_with(fn {_, i} -> rem(i, 2) == 1 end)

    reduce = fn xs -> Enum.reduce(xs, s, fn {d, _}, acc -> sync(d, acc) end) end

    %{
      writer: writer,
      first: hd(packets),
      full: full,
      cleared: clear(full),
      odd: reduce.(odd),
      even: reduce.(even),
      late: Enum.reduce(tl(packets), s, &sync/2)
    }
  end

  defp write(w, s, c, mode) do
    {:ok, _, updated, _} = D.put(w, s, c, "v", mode)
    updated
  end

  defp clear(s) do
    {:ok, empty, _} = D.clear(s, D.context(s))
    empty
  end

  defp sync(a, b) do
    {:ok, s} = D.sync(a, b)
    s
  end

  defp size(term) do
    {:ok, b} = Codec.encode(term)
    byte_size(b)
  end

  defp report(label, mode, fun) do
    s = fun.()
    for _ <- 1..@warmup, do: fun.()

    {times, reds} =
      Enum.unzip(
        for _ <- 1..@samples do
          {:reductions, r} = Process.info(self(), :reductions)
          start = System.monotonic_time(:nanosecond)
          fun.()
          elapsed = System.monotonic_time(:nanosecond) - start
          {:reductions, after_r} = Process.info(self(), :reductions)
          {elapsed / 1000, after_r - r}
        end
      )

    [median, p95] =
      for p <- [0.5, 0.95], do: Float.round(Enum.at(Enum.sort(times), ceil(p * @samples) - 1), 3)

    red = Enum.at(Enum.sort(reds), div(@samples, 2))

    IO.puts(
      "| #{label} | #{mode} | #{median} | #{p95} | #{red} | #{size(s)} | #{size(D.context(s))} |"
    )
  end
end

Compare.run()
