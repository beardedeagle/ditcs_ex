Code.require_file("memory.exs", __DIR__)

defmodule DITCSet.SyncProbe do
  alias DITCSet, as: D
  alias DITCSet.Clock
  @samples 101
  @sizes [32, 62, 64, 66, 68, 96, 128, 256, 512, 1024, 2048]
  @modes [:exact, :sparse, :mixed]

  def run(run) do
    IO.puts(
      "run,total_writes,left_size,right_size,layout,mode,median_us,p95_us,median_reductions,allocated_words,record_bytes,token_bytes"
    )

    {:ok, empty} = D.new("n", "k", "1")

    cases =
      for total <- @sizes,
          shape <- [:blocks, :alternating],
          mode <- @modes,
          do: {total, shape, mode}

    {x, y} = Enum.split(cases, rem(11 * div(run - 1, 2), length(cases)))
    cases = if rem(run, 2) == 0, do: Enum.reverse(y ++ x), else: y ++ x

    for {total, layout, mode} <- cases do
      {left, right, future} = build(total, layout, mode, empty)
      {:ok, merged} = D.sync(left, right)
      {live, token} = D.get(merged)
      true = map_size(live) == total

      for height <- 1..total do
        dot = {"n", <<>>, height}
        "x" = Map.fetch!(live, dot)
        true = D.contains?(token, dot)
        expected_left = on_left?(layout, height, total)
        ^expected_left = D.contains?(left, dot)
        true = D.contains?(right, dot) != expected_left
      end

      false = D.contains?(token, future)
      job = fn -> D.sync(left, right) end
      for _ <- 1..25, do: job.()

      {times, reds} =
        Enum.unzip(
          for _ <- 1..@samples do
            {:reductions, r0} = Process.info(self(), :reductions)
            start = System.monotonic_time(:nanosecond)
            result = job.()
            elapsed = System.monotonic_time(:nanosecond) - start
            {:reductions, r1} = Process.info(self(), :reductions)
            {:ok, ^merged} = result
            {elapsed / 1000, r1 - r0}
          end
        )

      sorted = Enum.sort(times)
      median = div(@samples, 2)

      IO.puts(
        Enum.join(
          [
            run,
            total,
            div(total, 2),
            div(total, 2),
            layout,
            mode,
            Enum.at(sorted, median),
            Enum.at(sorted, ceil(0.95 * @samples) - 1),
            Enum.at(Enum.sort(reds), median),
            BenchMemory.allocation(job),
            size(merged),
            size(token)
          ],
          ","
        )
      )
    end
  end

  defp size(value) do
    case D.Codec.encode(value) do
      {:ok, bytes} -> byte_size(bytes)
      {:error, :limit} -> "limit"
    end
  end

  defp on_left?(:blocks, i, total), do: i <= div(total, 2)
  defp on_left?(:alternating, i, _total), do: rem(i, 2) == 1

  defp representation(:mixed, true), do: :exact
  defp representation(:mixed, false), do: :sparse
  defp representation(mode, _), do: mode

  defp build(total, layout, mode, empty) do
    {:ok, writer} = Clock.seed("n")
    blind = D.blind(empty)

    {writer, left, right} =
      Enum.reduce(1..total, {writer, empty, empty}, fn i, {owner, left, right} ->
        on_left = on_left?(layout, i, total)
        chosen = representation(mode, on_left)
        {:ok, next, _, packet} = D.put(owner, empty, blind, "x", chosen)

        if on_left do
          {:ok, inserted} = D.sync(left, packet)
          {next, inserted, right}
        else
          {:ok, inserted} = D.sync(right, packet)
          {next, left, inserted}
        end
      end)

    {:ok, _, _, future_delta} = D.put(writer, empty, blind, "y", :exact)
    [future] = Map.keys(elem(D.get(future_delta), 0))
    {left, right, future}
  end
end

run = List.first(System.argv(), "1")
DITCSet.SyncProbe.run(String.to_integer(run))
