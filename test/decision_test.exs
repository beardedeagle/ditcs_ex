defmodule DecisionTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.Commit
  alias FaultAdapter, as: A

  @scope {"n", "k", "i"}

  setup do
    {:ok, s, root} = Commit.new("n", "a")
    {:ok, empty} = Commit.read(s, @scope)
    %{s: s, root: root, token: D.blind(empty)}
  end

  defp stage(s, id, command) do
    {:ok, p} = Commit.propose(s, "a", id, command)
    p
  end

  defp read(s) do
    {:ok, r} = Commit.read(s, @scope)
    r
  end

  defp split(s, root) do
    {:ok, s, %{revisions: [l, r]}} = Commit.decide(s, stage(s, "f", {:fork, root, "a"}))
    {s, l, r}
  end

  test "independent decisions name disjoint successors and commute across scopes", %{
    s: s,
    root: root,
    token: c
  } do
    {s, l, r} = split(s, root)
    {:ok, other} = D.new("n", "other", "i")
    a = stage(s, "same", {:put, l, c, "x", :exact})
    b = stage(s, "same", {:put, r, D.blind(other), "y", :sparse})
    assert MapSet.disjoint?(D.Adapter.conflict_keys(a), D.Adapter.conflict_keys(b))
    {:ok, left, %{revisions: [x]} = oa} = Commit.decide(s, a)
    {:ok, right, %{revisions: [y]} = ob} = Commit.decide(s, b)
    refute x == y
    refute Map.has_key?(left.owners, y)
    assert {:ok, both, ^oa} = Commit.decide(right, a)
    assert {:ok, ^both, ^ob} = Commit.decide(left, b)
    # Separate protected subsets with disjoint owner, record and request keys.
    {:ok, only_a, ^oa} = Commit.decide(%{s | owners: Map.take(s.owners, [l]), requests: %{}}, a)
    {:ok, only_b, ^ob} = Commit.decide(%{s | owners: Map.take(s.owners, [r]), requests: %{}}, b)

    for field <- [:owners, :requests, :heads, :records] do
      combined = Map.merge(Map.fetch!(only_a, field), Map.fetch!(only_b, field))

      assert Map.merge(Map.fetch!(s, field) |> Map.drop([l, r]), combined) ==
               Map.fetch!(both, field)
    end

    assert {:error, :stale} = Commit.decide(both, stage(s, "join", {:join, l, r}))
    assert {:ok, _, %{revisions: [z]}} = Commit.decide(both, stage(both, "joined", {:join, y, x}))
    refute z in [root, l, r, x, y]
  end

  test "same record, different owners and a shared request key", %{s: s, root: root, token: c} do
    {s, l, r} = split(s, root)
    a = stage(s, "same", {:put, l, c, "x", :exact})
    b = stage(s, "same", {:put, r, c, "y", :sparse})
    retry = stage(s, "same", {:put, r, c, "x", :exact})
    refute MapSet.disjoint?(D.Adapter.conflict_keys(a), D.Adapter.conflict_keys(b))
    {:ok, first, receipt} = Commit.decide(s, a)
    assert {:error, :request_conflict} = Commit.decide(first, b)
    assert {:ok, ^first, ^receipt} = Commit.decide(first, retry)
    assert {:ok, _} = Commit.peek(first, r)
    {:ok, second, _} = Commit.decide(s, b)
    assert {:error, :request_conflict} = Commit.decide(second, a)
    fresh = stage(s, "unique", {:put, r, c, "y", :sparse})
    {:ok, both, _} = Commit.decide(first, fresh)
    assert Enum.sort(Map.values(read(both).live)) == ~w(x y)
  end

  test "a clear staged before sync preserves the other write in either order", %{
    s: s,
    root: root,
    token: c
  } do
    {s, l, r} = split(s, root)
    {:ok, first, _} = Commit.decide(s, stage(s, "a", {:put, l, c, "x", :sparse}))
    clear = stage(first, "del", {:clear, D.context(read(first))})

    {:ok, both, %{effect: delta}} =
      Commit.decide(first, stage(first, "b", {:put, r, c, "y", :exact}))

    {:ok, x, receipt} = Commit.decide(both, clear)
    {:ok, y, ^receipt} = Commit.decide(%{both | records: first.records}, clear)
    assert {:ok, ^x} = Commit.sync(y, delta)
    assert Map.values(read(x).live) == ["y"]
  end

  test "durable winners redo stale PUT and clear projections exactly once", %{
    s: s,
    root: root,
    token: c
  } do
    for mode <- [:exact, :sparse] do
      {a, receipt} = redo(A.open(s), "x", {:put, root, c, "x", mode})
      [next] = receipt.revisions
      saved = D.context(read(a.current))
      {:ok, both, _} = A.commit(a, stage(a.current, "y", {:put, next, c, "y", mode}))
      {cleared, _} = redo(both, "clear", {:clear, saved})
      assert read(cleared.current).live == %{{"n", <<>>, 2} => "y"}
      assert {:ok, ^cleared, ^receipt} = A.recover(cleared, @scope, "a", "x")
    end
  end

  defp redo(a, id, command) do
    p = stage(a.current, id, command)
    {:ok, expected, receipt} = Commit.decide(a.current, p)
    assert {:error, behind, :pending} = A.commit(%{a | fault: :after_decision}, p)
    assert behind.current.owners == expected.owners
    assert behind.current.requests == expected.requests
    assert behind.current.records == a.current.records
    refute read(behind.current) == read(expected)
    assert {:ok, restored, ^receipt} = A.recover(behind, @scope, "a", id)
    assert restored.current == expected
    assert {:ok, ^restored, ^receipt} = A.recover(restored, @scope, "a", id)
    {restored, receipt}
  end

  test "a stale mixed checkpoint restores historical fingerprints and effects", %{
    s: s,
    root: root,
    token: c
  } do
    {:ok, s, %{revisions: [rev]}} =
      Commit.decide(s, stage(s, "sparse", {:put, root, c, "s", :sparse}))

    saved = D.context(read(s))

    {:ok, s, %{revisions: [rev]}} =
      Commit.decide(s, stage(s, "blind", {:put, rev, c, "b", :exact}))

    {:ok, s, %{revisions: [rev]} = old} =
      Commit.decide(s, stage(s, "stale", {:put, rev, saved, "x", :exact}))

    before = D.context(old.effect)

    {:ok, s, %{revisions: [rev]} = linked} =
      Commit.decide(s, stage(s, "link", {:put, rev, before, "y", :exact}))

    {:ok, s, _} =
      Commit.decide(s, stage(s, "replace", {:put, rev, D.context(read(s)), "z", :exact}))

    assert {:ok, ^s, ^old} = Commit.recover(s, @scope, "a", "stale")
    retry = stage(s, "link", {:put, root, before, "y", :exact})
    assert {:ok, ^s, ^linked} = Commit.decide(s, retry)
    assert {:error, :indeterminate} = Commit.recover(s, @scope, "other", "link")

    assert {:error, :request_conflict} =
             Commit.propose(s, "a", "link", {:put, rev, saved, "y", :exact})

    assert Map.values(read(s).live) == ["z"]
  end

  test "repeated split, independent progress and reversed joins never reuse an issued revision",
       %{s: s, root: root} do
    Enum.reduce(1..96, {s, root, MapSet.new([root])}, fn i, {s, rev, seen} ->
      {:ok, s, %{revisions: [l, r]}} = Commit.decide(s, stage(s, <<"f", i>>, {:fork, rev, "a"}))
      {:ok, s, %{revisions: [next]}} = Commit.decide(s, stage(s, <<"v", i>>, {:void, l}))
      {:ok, s, %{revisions: [joined]}} = Commit.decide(s, stage(s, <<"j", i>>, {:join, r, next}))
      issued = MapSet.new([l, r, next, joined])
      assert MapSet.size(issued) == 4
      assert MapSet.disjoint?(issued, seen)
      {s, joined, MapSet.union(issued, seen)}
    end)
  end

  test "all sequential exact outcomes survive stale reads and snapshot restore", %{
    s: s,
    root: root
  } do
    {requests, {s, last}} =
      Enum.map_reduce(1..256, {s, root}, fn i, {s, rev} ->
        id = <<i::16>>
        cmd = {:put, rev, D.context(read(s)), id, :exact}
        {:ok, next, %{revisions: [new]} = receipt} = Commit.decide(s, stage(s, id, cmd))
        {{id, cmd, receipt}, {next, new}}
      end)

    # Private, locally created term, never network input.
    bytes = :erlang.term_to_binary(s)
    restored = :erlang.binary_to_term(bytes, [:safe])
    assert s == restored
    assert map_size(s.requests) == 256

    for {id, cmd, receipt} <- requests do
      assert {:ok, ^s, ^receipt} = Commit.recover(restored, @scope, "a", id)
      retry = stage(restored, id, put_elem(cmd, 1, last))
      assert {:ok, ^s, ^receipt} = Commit.decide(restored, retry)

      assert {:error, :request_conflict} =
               Commit.propose(restored, "a", id, put_elem(cmd, 4, :sparse))

      assert {:error, :request_conflict} =
               Commit.propose(restored, "a", id, put_elem(cmd, 2, D.context(read(s))))
    end

    assert byte_size(bytes) < 256 * 1024

    missing = %{
      restored
      | requests:
          Map.delete(restored.requests, DITCSet.Requests.storage_key({@scope, "a", <<4::16>>}))
    }

    assert {:error, :indeterminate} = Commit.recover(missing, @scope, "a", <<200::16>>)
    assert {:error, _, :indeterminate} = A.recover(A.open(missing), @scope, "a", <<200::16>>)
  end
end
