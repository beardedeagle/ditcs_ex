defmodule DITCSet.Clock do
  @moduledoc """
  Pure writer transitions. Each successful change consumes its input writers
  logically. Enforce this at commitment, including for transfers and forks.
  Only receive genuine, committed snapshots. Never publish tentative outputs.
  """

  alias DITCSet.Tree
  @enforce_keys [:namespace, :id, :tree]
  defstruct @enforce_keys
  @opaque t :: %__MODULE__{namespace: binary(), id: Tree.id(), tree: Tree.t()}
  @type dot :: {binary(), bitstring(), pos_integer()}
  @type footprint :: [{bitstring(), pos_integer(), pos_integer()}]
  @type error ::
          {:error, :namespace | :overlap | :invalid_writer | :invalid_snapshot | :invalid_input}
  defmodule Snapshot do
    @moduledoc "Anonymous allocation history. It conveys no write rights."
    @enforce_keys [:namespace, :tree]
    defstruct @enforce_keys
    @opaque t :: %__MODULE__{namespace: binary(), tree: DITCSet.Tree.t()}
  end

  @type stamp :: t() | Snapshot.t()

  @doc "Create the sole initial writer for a new binary namespace."
  @spec seed(binary()) :: {:ok, t()} | error()
  def seed(n) when is_binary(n), do: {:ok, %__MODULE__{namespace: n, id: 1, tree: 0}}
  def seed(_), do: {:error, :namespace}

  @doc false
  @spec check_writer(t(), binary()) :: :ok | {:error, :scope | :invalid_input}
  def check_writer(%__MODULE__{namespace: n}, n), do: :ok
  def check_writer(%__MODULE__{}, _), do: {:error, :scope}
  def check_writer(_, _), do: {:error, :invalid_input}

  @doc false
  @spec revision(t(), non_neg_integer()) :: {binary(), non_neg_integer()}
  def revision(%__MODULE__{namespace: n, id: id}, generation),
    do: {n, DITCSet.Ownership.number(generation, id)}

  # Reuse the projected tree only after matching its complete value.
  @doc false
  @spec share(t(), Tree.t()) :: t()
  def share(%__MODULE__{tree: tree} = w, tree), do: %{w | tree: tree}

  # Legacy snapshots materialized single-cell updates. After migration
  # the same cell may have been focused at a later step. Check the full
  # event tree and use only the independently replayed stamp thereafter.
  @doc false
  @spec check_legacy_tree(t(), term()) :: :ok
  def check_legacy_tree(
        %__MODULE__{namespace: n, id: id, tree: {:focus, path, point, _, h} = focus},
        %__MODULE__{namespace: n, id: id, tree: stored}
      ) do
    expected = Tree.materialize(focus)

    case stored do
      ^expected ->
        :ok

      {:focus, ^path, ^point, _, ^h} ->
        ^expected = Tree.materialize(stored)
        :ok

      _ ->
        throw(:invalid)
    end
  end

  @doc "Partition rights, preserving the full history on both successors."
  @spec fork(t()) :: {:ok, t(), t()} | error()
  def fork(%__MODULE__{id: id} = w) when id != 0 do
    {a, b} = Tree.split(id)
    w = %{w | tree: Tree.materialize(w.tree)}
    {:ok, %{w | id: a}, %{w | id: b}}
  end

  def fork(_), do: {:error, :invalid_writer}

  @doc "Retire both inputs into one writer. Overlapping rights are invalid."
  @spec join(t(), t()) :: {:ok, t()} | error()
  def join(%__MODULE__{namespace: n} = a, %__MODULE__{namespace: n} = b) do
    with {:ok, id} <- Tree.unite(a.id, b.id),
         do: {:ok, %{a | id: id, tree: Tree.merge(a.tree, b.tree)}}
  end

  def join(%__MODULE__{}, %__MODULE__{}), do: {:error, :namespace}
  def join(_, _), do: {:error, :invalid_writer}

  @doc "Copy just the allocation history, leaving the source usable."
  @spec peek(t()) :: Snapshot.t() | error()
  def peek(%__MODULE__{} = w),
    do: %Snapshot{namespace: w.namespace, tree: Tree.materialize(w.tree)}

  def peek(_), do: {:error, :invalid_writer}

  @doc "Receive a trusted anonymous history and retain local rights."
  @spec observe(t(), Snapshot.t()) :: {:ok, t()} | error()
  def observe(%__MODULE__{namespace: n, tree: {:focus, _, _, _, _} = focus} = w, %Snapshot{
        namespace: n,
        tree: other
      }) do
    prior = Tree.materialize(focus)

    case Tree.merge(prior, other) do
      ^prior -> {:ok, w}
      merged -> {:ok, %{w | tree: merged}}
    end
  end

  def observe(%__MODULE__{namespace: n, tree: prior} = w, %Snapshot{namespace: n} = s) do
    case Tree.merge(prior, s.tree) do
      ^prior -> {:ok, w}
      tree -> {:ok, %{w | tree: tree}}
    end
  end

  def observe(%__MODULE__{}, %Snapshot{}), do: {:error, :namespace}
  def observe(%__MODULE__{}, _), do: {:error, :invalid_snapshot}
  def observe(_, _), do: {:error, :invalid_writer}

  @doc "Receive first, then take a pure local step."
  @spec event(t(), Snapshot.t()) :: {:ok, t(), dot(), footprint()} | error()
  def event(w, s) do
    with {:ok, current} <- observe(w, s), do: event(current)
  end

  @doc "Return the successor, one namespaced witness, and inclusive ranges by untrimmed cell path."
  @spec event(t()) :: {:ok, t(), dot(), footprint()} | error()
  def event(%__MODULE__{id: {:cell, _, _}, tree: {:focus, path, _, _, _}} = w) do
    {:ok, next, {_, _, h} = dot, []} = issue(w, :exact)
    {:ok, next, dot, [{path, h, h}]}
  end

  def event(%__MODULE__{id: id} = w) when id != 0 do
    id = Tree.expand(id)
    tree = Tree.step(id, w.tree)
    [{first, _, h} | _] = ranges = Tree.diff(w.tree, tree, id)
    {:ok, %{w | tree: Tree.focus(w.id, tree, h)}, {w.namespace, Tree.endpoint(first), h}, ranges}
  end

  def event(_), do: {:error, :invalid_writer}

  # PUT consumes the normalized region. Only the public event operation
  # needs the full list of cell paths. Retain scalar issuance unchanged.
  @doc false
  @spec issue_write(t(), :exact | :sparse) ::
          {:ok, t(), dot(), footprint() | {:footprint, DITCSet.Region.t()}} | error()
  def issue_write(%__MODULE__{tree: {:focus, _, _, _, _}} = w, :sparse), do: event(w)

  def issue_write(%__MODULE__{id: id, tree: previous} = w, :sparse)
      when id != 0 and (id != 1 or not is_integer(previous)) do
    id = Tree.expand(id)
    tree = Tree.step(id, previous)
    {region, point, h} = DITCSet.Region.footprint(previous, tree, id)
    {:ok, %{w | tree: Tree.focus(w.id, tree, h)}, {w.namespace, point, h}, {:footprint, region}}
  end

  def issue_write(w, mode), do: issue(w, mode)

  @doc false
  @spec issue(t(), :exact | :sparse) :: {:ok, t(), dot(), footprint()} | error()
  def issue(%__MODULE__{id: 1, tree: h} = w, mode)
      when is_integer(h) and mode in [:exact, :sparse] do
    next = h + 1
    ranges = if mode == :sparse, do: [{<<>>, next, next}], else: []
    {:ok, %{w | tree: next}, {w.namespace, <<>>, next}, ranges}
  end

  def issue(w, :sparse), do: event(w)

  def issue(%__MODULE__{id: {:cell, _, _}, tree: {:focus, _, point, _, h} = tree} = w, :exact) do
    {:ok, %{w | tree: put_elem(tree, 4, h + 1)}, {w.namespace, point, h + 1}, []}
  end

  def issue(%__MODULE__{id: id} = w, :exact) when id != 0 do
    id = Tree.expand(id)
    tree = Tree.step(id, w.tree)
    {first, h} = Tree.witness(w.tree, tree, id)
    {:ok, %{w | tree: Tree.focus(w.id, tree, h)}, {w.namespace, Tree.endpoint(first), h}, []}
  end

  def issue(_, _), do: {:error, :invalid_writer}

  @doc "Pointwise allocation order. Different namespaces are incomparable."
  @spec leq?(stamp(), stamp()) :: boolean()
  def leq?(%left{namespace: n, tree: a}, %right{namespace: n, tree: b})
      when left in [__MODULE__, Snapshot] and right in [__MODULE__, Snapshot],
      do: Tree.leq?(a, b)

  def leq?(_, _), do: false

  @doc "Height at a dyadic point, continuing with zeros beyond its last bit."
  @spec height(stamp(), bitstring()) :: non_neg_integer() | error()
  def height(%kind{tree: tree}, bits) when kind in [__MODULE__, Snapshot] and is_bitstring(bits),
    do: Tree.height(tree, bits)

  def height(_, _), do: {:error, :invalid_input}

  @doc "Whether a writer owns the point at the left endpoint of this path."
  @spec owns?(stamp(), bitstring()) :: boolean()
  def owns?(%__MODULE__{id: id}, bits) when is_bitstring(bits), do: Tree.owns?(id, bits)
  def owns?(_, _), do: false

  @doc "Test an issued witness against a complete allocation history."
  @spec seen?(stamp(), dot()) :: boolean()
  def seen?(%kind{namespace: n} = w, {n, x, h})
      when kind in [__MODULE__, Snapshot] and is_bitstring(x) and is_integer(h) and h > 0,
      do: Tree.point?(x) and height(w, x) >= h

  def seen?(_, _), do: false
end
