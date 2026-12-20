defmodule FaultAdapter do
  @moduledoc false
  @behaviour DITCSet.Adapter
  alias DITCSet.Commit
  defstruct [:current, :fence, :pending, :fault]

  # Simulate an independent surviving copy, including clears and request bindings.
  def open(s), do: %__MODULE__{current: s, fence: s}

  @impl true
  def commit(%{pending: nil, current: s, fence: fence} = a, p) when s == fence do
    clean = %{a | fault: nil}

    case Commit.decide(s, p) do
      {:error, :indeterminate} ->
        {:error, %{clean | pending: :unknown}, :indeterminate}

      {:error, reason} ->
        {:error, clean, reason}

      {:ok, next, outcome} ->
        durable = open(next)

        case a.fault do
          :before ->
            {:error, clean, :private_abort}

          :after_decision ->
            lagging = %{next | records: s.records}
            {:error, %{open(lagging) | pending: p.key}, :pending}

          :missing_evidence ->
            {:error, %{clean | pending: :unknown, fence: :unavailable}, :indeterminate}

          :lost_reply ->
            {:error, durable, :lost_reply}

          nil ->
            {:ok, durable, outcome}
        end
    end
  end

  def commit(a, _), do: {:error, a, :indeterminate}

  @impl true
  def recover(a, domain, caller, id) do
    key = {domain, caller, id}

    case a.pending do
      ^key when a.current == a.fence -> restore(a, a.current, key)
      nil when a.current == a.fence -> restore(a, a.current, key)
      _ -> {:error, a, :indeterminate}
    end
  end

  defp restore(a, s, {d, c, i}) do
    case Commit.recover(s, d, c, i) do
      {:ok, current, outcome} -> {:ok, open(current), outcome}
      {:error, why} -> {:error, %{a | pending: :unknown}, why}
    end
  end
end
