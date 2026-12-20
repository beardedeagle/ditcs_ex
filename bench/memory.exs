defmodule BenchMemory do
  @moduledoc false
  def call(job), do: job.()

  # Trace one separate call in this disposable benchmark VM.
  def allocation(job) do
    mfa = {__MODULE__, :call, 1}
    :erlang.trace(self(), true, [:call])
    1 = :erlang.trace_pattern(mfa, true, [:call_memory])
    call(job)
    {:call_memory, [{_, 1, words}]} = :erlang.trace_info(mfa, :call_memory)
    :erlang.trace_pattern(mfa, false, [:call_memory])
    :erlang.trace(self(), false, [:call])
    words
  end

  # Start each control on a fresh heap. When the size is specified,
  # reject the measurement if even one collection occurred.
  def isolate(job, heap) do
    parent = self()
    options = if heap, do: [:monitor, min_heap_size: heap], else: [:monitor]

    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          receive do
            :measure -> send(parent, {self(), job.()})
          end
        end,
        options
      )

    if heap, do: :erlang.trace(pid, true, [:garbage_collection])
    send(pid, :measure)

    receive do
      {^pid, result} ->
        if heap, do: verify_gc(pid)
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, _, _, reason} ->
        exit(reason)
    end
  end

  defp verify_gc(pid) do
    marker = :erlang.trace_delivered(pid)

    receive do
      {:trace, ^pid, kind, _} -> raise "collection during allocation control: #{kind}"
      {:trace_delivered, ^pid, ^marker} -> :ok
    end
  end
end
