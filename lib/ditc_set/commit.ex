defmodule DITCSet.Commit do
  @moduledoc """
  Pure transitions for one protected namespace. A storage adapter must serialize
  decisions against authoritative state and persist the result before publication.
  All inputs here are private trusted terms, including authenticated caller names,
  complete client tokens and received histories. Never accept a remote proposal.

  Each revision is single-use. A transfer changes the holder while preserving
  the stamp. A fork assigns the left share to the caller and names the right
  holder. A join retires two revisions of the same holder. Transfer first if
  combining different holders. A void consumes one event irrevocably.
  """
  alias DITCSet.{Clock, History, Image, Lineage, Ownership, Region, Requests, Token}
  @type revision :: {binary(), non_neg_integer()}
  @type domain :: DITCSet.scope() | :ownership
  @type command ::
          {:put, revision(), Token.t(), binary(), DITCSet.mode()}
          | {:clear, Token.t()}
          | {:fork, revision(), binary()}
          | {:transfer, revision(), binary()}
          | {:join, revision(), revision()}
          | {:receive, revision(), Clock.Snapshot.t()}
          | {:void, revision()}
  @type error ::
          DITCSet.error() | {:error, :stale | :unauthorized | :request_conflict | :indeterminate}
  @type effect :: DITCSet.t() | {:void, Clock.dot()} | :ownership
  @typep owner :: {binary(), Clock.t(), non_neg_integer()}
  @typep key :: {domain(), binary(), binary()}
  # Retain the legacy diagnostic field for observers of the reference model.
  # It stays constant and never participates in revision allocation.
  defstruct [
    :namespace,
    :founder,
    serial: 0,
    shares: %{},
    previous: %{},
    values: %{},
    anchors: nil,
    journal: nil,
    lineage: nil,
    checkpoints: %{},
    received: %{},
    heads: %{},
    owners: %{},
    records: %{},
    requests: %{}
  ]

  defmodule Proposal do
    @moduledoc "Private candidate. Discard only if provably unexposed and uncommitted."
    @derive {Inspect, except: [:plan, :fingerprint]}
    @enforce_keys [:namespace, :key, :fingerprint, :plan]
    defstruct @enforce_keys

    @opaque t :: %__MODULE__{
              namespace: binary(),
              key: tuple(),
              fingerprint: tuple(),
              plan: tuple()
            }
  end

  defmodule Outcome do
    @moduledoc "Recoverable effect and successor revision references. Publish only after durable acceptance."
    @enforce_keys [:effect, :revisions]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            effect: DITCSet.Commit.effect(),
            revisions: [DITCSet.Commit.revision()]
          }
  end

  @opaque t :: %__MODULE__{
            namespace: binary(),
            serial: non_neg_integer(),
            owners: %{optional(revision()) => owner()},
            records: %{optional(DITCSet.scope()) => DITCSet.t()},
            checkpoints: map(),
            received: map(),
            heads: %{optional(DITCSet.scope()) => tuple()},
            requests: %{optional(key() | binary()) => tuple()}
          }

  @doc "Initialize exactly once. The adapter must durably establish this initial revision."
  @spec new(binary(), binary()) :: {:ok, t(), revision()} | error()
  def new(n, holder) when is_binary(holder) do
    with {:ok, w} <- Clock.seed(n) do
      root = {n, 0}
      {:ok, %__MODULE__{namespace: n, founder: holder, owners: %{root => {holder, w, 0}}}, root}
    end
  end

  def new(_, _), do: {:error, :invalid_input}

  @doc "Read the current record or its empty initial state."
  @spec read(t(), DITCSet.scope()) :: {:ok, DITCSet.t()} | error()
  def read(%__MODULE__{namespace: n} = s, {n, k, i} = scope) do
    case Map.fetch(s.records, scope) do
      {:ok, _} = found -> found
      :error -> DITCSet.new(n, k, i)
    end
  end

  def read(_, _), do: {:error, :scope}

  @doc "Take an anonymous copy of a current revision."
  @spec peek(t(), revision()) :: {:ok, Clock.Snapshot.t()} | error()
  def peek(%__MODULE__{} = s, revision) do
    case Map.fetch(s.owners, revision) do
      {:ok, {_, w, _}} -> {:ok, Clock.peek(w)}
      :error -> {:error, :stale}
    end
  end

  @doc "Merge a trusted committed record or delta in the same transaction domain as decisions."
  @spec sync(t(), DITCSet.t()) :: {:ok, t()} | error()
  def sync(s, delta) do
    with {_, _, _} = k <- DITCSet.scope(delta),
         {:ok, current} <- read(s, k),
         {:ok, merged} <- DITCSet.sync(current, delta) do
      {:ok, %{s | records: Map.put(s.records, k, merged)}}
    end
  end

  @doc """
  Stage a private candidate. A request is unique per domain, caller and binary ID.
  A PUT retry can target a new revision but must repeat the original context,
  payload and representation. Keep the returned term within the trust boundary.
  """
  @spec propose(t(), binary(), binary(), command()) :: {:ok, Proposal.t()} | error()
  def propose(%__MODULE__{} = s, caller, id, command)
      when is_binary(caller) and is_binary(id) and is_tuple(command) do
    {domain, fingerprint} = fingerprint(command)
    key = {domain, caller, id}

    case proposal_receipt(s, key) do
      {:ok, {stored, _}} when stored === fingerprint ->
        proposal(s, key, stored, {:retry})

      {:ok, {stored, _}} ->
        if same_command?(stored, fingerprint),
          do: proposal(s, key, stored, {:retry}),
          else: {:error, :request_conflict}

      {:error, _} = error ->
        error

      :error ->
        with {:ok, candidate} <- plan(s, caller, command) do
          proposal(s, key, fingerprint, candidate)
        end
    end
  end

  def propose(_, _, _, _), do: {:error, :invalid_input}

  defp proposal_receipt(s, key) do
    case verified(s, key) do
      {:absorbed, receipt} -> {:ok, receipt}
      result -> result
    end
  end

  defp proposal(s, key, fingerprint, plan) do
    {:ok, %Proposal{namespace: s.namespace, key: key, fingerprint: fingerprint, plan: plan}}
  end

  defp fingerprint({:put, _, c, v, mode}), do: {DITCSet.scope(c), {:put, c, v, mode}}
  defp fingerprint({:clear, c} = command), do: {DITCSet.scope(c), command}
  defp fingerprint(command), do: {:ownership, command}

  defp owner(s, caller, rev) do
    case Map.fetch(s.owners, rev) do
      {:ok, {^caller, w, _}} -> {:ok, w}
      {:ok, _} -> {:error, :unauthorized}
      :error -> {:error, :stale}
    end
  end

  defp plan(s, caller, {:put, rev, c, v, mode}) do
    with {:ok, w} <- owner(s, caller, rev),
         {:ok, record} <- read(s, DITCSet.scope(c)),
         {:ok, next, delta, region} <- DITCSet.prepare_write(w, record, c, v, mode) do
      {:ok, {[rev], [{caller, next}], {delta, region}}}
    end
  end

  defp plan(s, _, {:clear, c}) do
    with {:ok, record} <- read(s, DITCSet.scope(c)),
         {:ok, delta} <- DITCSet.prepare_clear(record, c),
         do: {:ok, {[], [], delta}}
  end

  defp plan(s, caller, {:fork, rev, who}) when is_binary(who) do
    with {:ok, w} <- owner(s, caller, rev),
         {:ok, l, r} <- Clock.fork(w),
         do: {:ok, {[rev], [{caller, l}, {who, r}], :ownership}}
  end

  defp plan(s, caller, {:transfer, rev, who}) when is_binary(who) do
    with {:ok, w} <- owner(s, caller, rev), do: {:ok, {[rev], [{who, w}], :ownership}}
  end

  defp plan(s, caller, {:join, left, right}) do
    with {:ok, l} <- owner(s, caller, left),
         {:ok, r} <- owner(s, caller, right),
         {:ok, w} <- Clock.join(l, r),
         do: {:ok, {[left, right], [{caller, w}], :ownership}}
  end

  defp plan(s, caller, {:receive, rev, snapshot}) do
    with {:ok, w} <- owner(s, caller, rev),
         {:ok, next} <- Clock.observe(w, snapshot),
         do: {:ok, {[rev], [{caller, next}], :ownership}}
  end

  defp plan(s, caller, {:void, rev}) do
    with {:ok, w} <- owner(s, caller, rev),
         {:ok, next, dot, _} <- Clock.issue(w, :exact),
         do: {:ok, {[rev], [{caller, next}], {:void, dot}}}
  end

  defp plan(_, _, _), do: {:error, :invalid_input}

  @doc """
  Compute the all-or-nothing successor against current protected state.
  Call inside the adapter's conditional transaction. The result itself is private
  until the state, request evidence and outcome are durable together.
  """
  @spec decide(t(), Proposal.t()) :: {:ok, t(), Outcome.t()} | error()
  def decide(
        %__MODULE__{namespace: n} = s,
        %Proposal{namespace: n, key: key, fingerprint: fp, plan: plan}
      ) do
    resolve(s, key, fp, plan)
  end

  def decide(_, _), do: {:error, :invalid_input}

  @doc """
  Replay a recognized command inside one protected transaction.

  Authenticate the caller and protect the scoped request and affected record
  before lookup. Persist the repaired state before replying. A missing decision
  is indeterminate. This operation never allocates or consumes a revision.
  """
  @spec retry(t(), binary(), binary(), command()) :: {:ok, t(), Outcome.t()} | error()
  def retry(%__MODULE__{} = s, caller, id, command)
      when is_binary(caller) and is_binary(id) and is_tuple(command) do
    {domain, fp} = fingerprint(command)
    resolve(s, {domain, caller, id}, fp, {:retry})
  end

  def retry(_, _, _, _), do: {:error, :invalid_input}

  defp resolve(s, key, fp, plan) do
    # The authoritative lookup selects the winner even on an exact retry.
    case verified(s, key) do
      {:absorbed, {^fp, outcome}} ->
        {:ok, s, outcome}

      {:absorbed, {stored, outcome}} ->
        if same_command?(stored, fp), do: {:ok, s, outcome}, else: {:error, :request_conflict}

      {:ok, {^fp, outcome}} ->
        replay(s, outcome)

      {:ok, {stored, outcome}} ->
        replay_matching(s, stored, fp, outcome)

      {:error, _} = error ->
        error

      :error when plan == {:retry} ->
        {:error, :indeterminate}

      :error ->
        advance(s, key, fp, plan)
    end
  end

  defp replay_matching(s, stored, fp, outcome) do
    if same_command?(stored, fp), do: replay(s, outcome), else: {:error, :request_conflict}
  end

  # A legacy receipt and a freshly decoded token can have different
  # spatial layouts. No other part of the fingerprint may change.
  defp same_command?({:put, a, v, m}, {:put, b, v, m}), do: same_read?(a, b)
  defp same_command?({:clear, a}, {:clear, b}), do: same_read?(a, b)
  defp same_command?(_, _), do: false

  defp same_read?(%Token{scope: k, history: %History{} = a}, %Token{
         scope: k,
         history: %History{} = b
       }),
       do: %{a | region: b.region} === b and Region.equivalent?(a.region, b.region)

  defp same_read?(_, _), do: false

  defp advance(s, key, fp, {inputs, successors, effect}) do
    if Enum.all?(inputs, &Map.has_key?(s.owners, &1)) do
      generation =
        Enum.reduce(inputs, 0, fn rev, g ->
          max(g, elem(Map.fetch!(s.owners, rev), 2))
        end) + 1

      issued =
        Enum.map(successors, fn {holder, w} ->
          revision = Clock.revision(w, generation)
          {revision, {holder, w, generation}}
        end)

      owners = Map.merge(Map.drop(s.owners, inputs), Map.new(issued))

      {delta, region} =
        case effect do
          {%DITCSet{}, _} -> effect
          other -> {other, nil}
        end

      outcome = %Outcome{effect: delta, revisions: Enum.map(issued, &elem(&1, 0))}

      with {:ok, next, ^outcome} <- apply_new(%{s | owners: owners}, fp, outcome, region) do
        next = Ownership.retire(next, inputs, fp, outcome, s.owners)
        {:ok, Requests.store(next, key, fp, outcome, region, s.records), outcome}
      end
    else
      {:error, :stale}
    end
  end

  # A complete current read supersedes every local binding. Recheck at
  # decision, since another transaction may have landed since staging.
  defp apply_new(s, {:put, token, _, _}, %{effect: delta} = o, region) do
    scope = DITCSet.scope(token)

    with {:ok, current} <- read(s, scope),
         {:ok, updated} <- DITCSet.merge_write(current, token, delta, region) do
      {:ok, %{s | records: Map.put(s.records, scope, updated)}, o}
    end
  end

  defp apply_new(s, {:clear, token}, outcome, _), do: apply_context(s, token, outcome)
  defp apply_new(s, _, outcome, _), do: replay(s, outcome)

  defp apply_context(s, %{scope: k, history: h}, %{effect: delta} = o) do
    case s.records do
      %{^k => %{history: ^h}} -> {:ok, %{s | records: Map.put(s.records, k, delta)}, o}
      _ -> replay(s, o)
    end
  end

  @opaque snapshot ::
            {:ditcset_snapshot_v1 | {:ditcset_snapshot_v2, non_neg_integer()}, non_neg_integer(),
             t()}

  @doc """
  Project a private, same-build image without derived checkpoint histories.
  Retain every immutable decision, owner, materialized record and linked head.
  The adapter must protect the complete image and an independent freshness fence.
  """
  @spec snapshot(t()) :: snapshot()
  def snapshot(%__MODULE__{} = s) do
    Image.project(s)
  end

  @doc """
  Restore an authenticated, independently verified current local snapshot.

  By default historical lookups reconstruct on demand until explicitly warmed.
  Use `:eager` to rebuild all checkpoints now. This is neither a wire decoder
  nor a proof of authority. Stop issuance on any uncertainty about the image.
  """
  @spec restore(snapshot(), :lazy | :eager) :: {:ok, t()} | {:error, :indeterminate}
  def restore(image, mode \\ :lazy)

  def restore(image, mode) when mode in [:lazy, :eager] do
    with {:ok, s} <- Image.load(image) do
      if mode == :lazy, do: {:ok, s}, else: warm(s)
    end
  end

  def restore(_, _), do: {:error, :indeterminate}

  @doc "Rebuild deferred checkpoints from the protected log without issuing or replaying."
  @spec warm(t()) :: {:ok, t()} | {:error, :indeterminate}
  def warm(%__MODULE__{} = s), do: Requests.warm(s)

  @doc "Rejoin an original effect. Missing evidence is indeterminate and must fence further issuance."
  @spec recover(t(), domain(), binary(), binary()) :: {:ok, t(), Outcome.t()} | error()
  def recover(%__MODULE__{} = s, domain, caller, id) do
    case verified(s, {domain, caller, id}) do
      {:absorbed, {_, outcome}} -> {:ok, s, outcome}
      {:ok, {_, outcome}} -> replay(s, outcome)
      _ -> {:error, :indeterminate}
    end
  end

  defp verified(s, key) do
    case Lineage.lookup(s, key) do
      :miss -> Requests.lookup(s, key)
      found -> found
    end
  end

  defp replay(s, %Outcome{effect: :ownership} = o), do: {:ok, s, o}
  defp replay(s, %Outcome{effect: {:void, _}} = o), do: {:ok, s, o}

  defp replay(s, %Outcome{effect: delta} = o) do
    with {:ok, next} <- sync(s, delta), do: {:ok, next, o}
  end
end
