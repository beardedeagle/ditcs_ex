defmodule DITCSet.Adapter do
  @moduledoc """
  Durable boundary for `DITCSet.Commit`. Implementations authenticate callers
  and inputs. Serialize decide/2, recover/4 and replica sync against current
  protected state. Check independent revision evidence, persist the entire
  decision atomically and only then return success. Block uncertain authorities
  until authoritative recovery. A timeout or missing operation proves no void.

  The handle may refer to storage. Copying a handle must never fork authority.
  The test adapter models a single serial schedule with an explicit state value.
  """
  alias DITCSet.Commit

  @doc """
  Protected keys for a trusted, private decision. Serialize overlaps including
  record sync and recovery. Validate authority and request evidence inside the
  transaction and atomically insert all successor revisions. Linked historical
  requests are immutable and must remain available. This function takes no locks.
  """
  @spec conflict_keys(Commit.Proposal.t()) :: MapSet.t()
  def conflict_keys(%Commit.Proposal{namespace: n, key: {domain, _, _} = key, plan: plan}) do
    inputs =
      case plan do
        {:retry} -> []
        {revs, _, _} -> revs
      end

    keys = MapSet.new(inputs, &{:owner, &1})
    keys = MapSet.put(keys, {:request, n, key})
    if domain == :ownership, do: keys, else: MapSet.put(keys, {:record, domain})
  end

  @type result :: {:ok, term(), Commit.Outcome.t()} | {:error, term(), atom()}
  @callback commit(handle :: term(), Commit.Proposal.t()) :: result()
  @callback recover(handle :: term(), Commit.domain(), binary(), binary()) :: result()
end
