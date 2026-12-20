# Run once with the new build, then with a pre-v3 build in another VM.
defmodule Interop do
  @moduledoc false
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec}

  def run(action, dir) do
    for levels <- [5, 6, 7], history <- [:exact, :sparse] do
      r = record(levels, history)

      for {purpose, obj} <- [record: r, token: D.context(r)] do
        file = Path.join(dir, "#{levels}-#{history}-#{purpose}.wire")
        exchange(action, file, purpose, obj)
      end
    end
  end

  defp workers(w, 0), do: [w]

  defp workers(w, n) do
    {:ok, l, r} = Clock.fork(w)
    workers(l, n - 1) ++ workers(r, n - 1)
  end

  defp record(levels, mode) do
    {:ok, s} = D.new("n", "k", "1")
    {:ok, w} = Clock.seed("n")

    {w, a} =
      Enum.reduce(1..128, {w, s}, fn _, {w, a} ->
        {:ok, w, _, _} = Clock.event(w)
        {:ok, w, a, _} = D.put(w, a, D.blind(s), "x", mode)
        {w, a}
      end)

    b =
      Enum.reduce(Enum.take_every(workers(w, levels), 2), s, fn w, acc ->
        {:ok, _, r, _} = D.put(w, acc, D.blind(s), "x", mode)
        r
      end)

    {:ok, r} = D.sync(a, b)
    r
  end

  defp exchange("new", file, _, obj) do
    {:ok, bin} = Codec.encode(obj)
    File.write!(file, bin, [:exclusive])
  end

  defp exchange("old", file, purpose, obj) do
    bin = File.read!(file)
    result = Codec.decode(bin, {"n", "k", "1"}, purpose, fn ^bin, _, _ -> :ok end)

    case Codec.encode(obj) do
      {:error, :limit} ->
        <<3, _::binary>> = bin
        {:error, :version} = result

      {:ok, ^bin} ->
        {:ok, ^obj} = result
    end

    IO.puts("#{Path.basename(file)} v#{:binary.first(bin)} checked")
  end
end

[action, dir] = System.argv()
Interop.run(action, dir)
