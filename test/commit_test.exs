defmodule CommitTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.{Clock, Commit}
  alias FaultAdapter, as: A
  @scope {"n", "workers", "i"}

  setup do
    {:ok, state, root} = Commit.new("n", "alice")
    {:ok, empty} = D.new("n", "workers", "i")
    %{a: A.open(state), root: root, c: D.blind(empty)}
  end

  defp stage(a, id, cmd, caller \\ "alice") do
    {:ok, p} = Commit.propose(a.current, caller, id, cmd)
    p
  end

  defp put(a, rev, id, c, value), do: stage(a, id, {:put, rev, c, value, :sparse})

  defp read(a) do
    {:ok, s} = Commit.read(a.current, @scope)
    D.get(s)
  end

  test "29.4 lost reply, intervening sync, supersession and repeated recognized retry", %{
    a: a,
    root: root,
    c: c
  } do
    {:ok, a, %{revisions: [left, right]}} = A.commit(a, stage(a, "fork", {:fork, root, "alice"}))
    p = put(a, left, "one", c, "8")
    assert {:error, a, :lost_reply} = A.commit(%{a | fault: :lost_reply}, p)
    {live, saved} = read(a)
    assert map_size(live) == 1
    {:ok, a, %{revisions: [right]}} = A.commit(a, put(a, right, "two", saved, "12"))
    {after_update, _} = read(a)
    assert Map.values(after_update) == ["12"]
    {:ok, a, outcome} = A.recover(a, @scope, "alice", "one")
    assert %{effect: %D{} = effect, revisions: [next]} = outcome
    assert elem(D.get(effect), 0) == live
    {:ok, pending} = Commit.peek(a.current, next)

    for retry <- [p, put(a, right, "one", c, "8")] do
      assert {:ok, recovered, ^outcome} = A.commit(a, retry)
      assert {^after_update, _} = read(recovered)
      assert {:ok, ^pending} = Commit.peek(recovered.current, next)
      assert recovered.current == a.current
    end

    assert {:error, :request_conflict} =
             Commit.propose(a.current, "alice", "one", {:put, next, c, "9", :sparse})

    assert {:error, :request_conflict} = Commit.propose(a.current, "alice", "one", {:clear, c})
  end

  test "29.5 stale parent fails even offline, children progress and handoffs consume", %{
    a: a,
    root: root,
    c: c
  } do
    old = put(a, root, "late", c, "8")
    {:ok, a, %{revisions: [l, r]}} = A.commit(a, stage(a, "fork", {:fork, root, "bob"}))
    assert {:error, _, :stale} = A.commit(a, old)
    assert {:error, :unauthorized} = Commit.propose(a.current, "alice", "steal", {:void, r})
    {:ok, a, %{revisions: [l]}} = A.commit(a, put(a, l, "a", c, "a"))
    {:ok, a, %{revisions: [r]}} = A.commit(a, stage(a, "b", {:put, r, c, "b", :exact}, "bob"))
    assert map_size(elem(read(a), 0)) == 2
    move = stage(a, "move", {:transfer, r, "alice"}, "bob")
    duplicate = stage(a, "duplicate", {:transfer, r, "alice"}, "bob")
    {:ok, a, %{revisions: [r]} = receipt} = A.commit(a, move)
    assert {:error, _, :stale} = A.commit(a, duplicate)
    assert {:ok, _, ^receipt} = A.commit(a, move)
    stale = stage(a, "retire", {:join, l, r})
    {:ok, a, %{revisions: [r], effect: {:void, d}}} = A.commit(a, stage(a, "void", {:void, r}))
    assert {:error, _, :stale} = A.commit(a, stale)
    {:ok, a, %{revisions: [joined]}} = A.commit(a, stage(a, "retire", {:join, l, r}))
    assert {:error, :stale} = Commit.peek(a.current, l)
    assert {:error, :stale} = Commit.peek(a.current, r)
    {:ok, snapshot} = Commit.peek(a.current, joined)
    assert Clock.seen?(snapshot, d)
    refute D.contains?(elem(read(a), 1), d)
    assert {:ok, _, %{effect: {:void, ^d}}} = A.recover(a, :ownership, "alice", "void")
  end

  test "two private proposals against one revision have one winner in either order", %{
    a: a,
    root: root,
    c: c
  } do
    x = put(a, root, "first", c, "x")
    y = put(a, root, "second", c, "y")

    for {p, q, v} <- [{x, y, "x"}, {y, x, "y"}] do
      {:ok, winner, _} = A.commit(a, p)
      assert {:error, _, :stale} = A.commit(winner, q)
      assert Map.values(elem(read(winner), 0)) == [v]
    end

    conflict = put(a, root, "first", c, "other")
    {:ok, winner, _} = A.commit(a, x)
    assert {:error, _, :request_conflict} = A.commit(winner, conflict)
  end

  test "a sync racing PUT survives either serialization order", %{a: a, root: root, c: c} do
    {:ok, a, %{revisions: [l, r]}} = A.commit(a, stage(a, "fork", {:fork, root, "alice"}))
    local = put(a, l, "left", c, "x")
    {:ok, remote, %{effect: delta}} = A.commit(a, put(a, r, "right", c, "y"))
    # Separate replica projection, with the same committed authority evidence.
    a = A.open(%{remote.current | records: %{}})
    {:ok, before} = Commit.sync(a.current, delta)
    {:ok, x, _} = A.commit(A.open(before), local)
    {:ok, y, _} = A.commit(a, local)
    {:ok, after_sync} = Commit.sync(y.current, delta)
    assert x.current == after_sync
    assert map_size(elem(read(x), 0)) == 2
  end

  test "crash cuts, clear recovery, evidence loss and independently surviving fence", %{
    a: a,
    root: root,
    c: c
  } do
    p = put(a, root, "write", c, "x")
    assert {:error, b, :private_abort} = A.commit(%{a | fault: :before}, p)
    assert b.current == a.current
    assert {:error, b, :pending} = A.commit(%{b | fault: :after_decision}, p)
    assert {:error, _, :indeterminate} = A.commit(b, p)
    assert {:error, _, :indeterminate} = A.recover(b, @scope, "alice", "unknown")
    assert {:ok, b, %{revisions: [rev]}} = A.recover(b, @scope, "alice", "write")
    {_, saved} = read(b)
    before_clear = b.current
    clear = stage(b, "clear", {:clear, saved})
    assert {:error, b, :lost_reply} = A.commit(%{b | fault: :lost_reply}, clear)
    assert {:error, _, :indeterminate} = A.commit(%{b | current: before_clear}, clear)
    assert {:ok, b, %{effect: delta}} = A.recover(b, @scope, "alice", "clear")
    assert D.get(delta) == {%{}, saved}
    assert {:ok, b, _} = A.commit(b, clear)
    assert {:ok, b, _} = A.recover(b, @scope, "alice", "write")
    assert read(b) == {%{}, saved}
    newer = put(b, rev, "next", c, "y")
    assert {:error, _, :indeterminate} = A.commit(%{b | current: a.current}, p)
    assert {:error, b, :indeterminate} = A.commit(%{b | fault: :missing_evidence}, newer)
    assert {:error, _, :indeterminate} = A.recover(b, @scope, "alice", "next")
    assert {:error, _, :indeterminate} = A.commit(b, newer)
  end

  test "a recognized retry without its decision evidence freezes issuance", %{
    a: a,
    root: rev,
    c: c
  } do
    {:ok, accepted, _} = A.commit(a, put(a, rev, "write", c, "8"))
    retry = put(accepted, rev, "write", c, "8")
    # This adapter sees a retry ticket but has lost the corresponding outcome.
    assert {:error, blocked, :indeterminate} = A.commit(a, retry)
    assert {:error, _, :indeterminate} = A.commit(blocked, put(a, rev, "another", c, "12"))
  end

  test "committed anonymous receive carries no rights and fences the old revision", %{
    a: a,
    root: root,
    c: c
  } do
    {:ok, a, %{revisions: [l, r]}} = A.commit(a, stage(a, "split", {:fork, root, "alice"}))
    {:ok, a, %{revisions: [l]}} = A.commit(a, put(a, l, "x", c, "x"))
    {:ok, s} = Commit.peek(a.current, l)
    old = put(a, r, "old", c, "old")
    {:ok, a, %{revisions: [next]}} = A.commit(a, stage(a, "see", {:receive, r, s}))
    assert {:error, _, :stale} = A.commit(a, old)
    {:ok, _, %{effect: delta}} = A.commit(a, put(a, next, "y", c, "y"))
    assert %{{"n", <<1::1>>, 1} => "y"} == elem(D.get(delta), 0)
  end
end
