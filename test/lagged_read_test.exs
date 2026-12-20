defmodule DITCSet.LaggedReadTest do
  use ExUnit.Case, async: true
  alias DITCSet.Commit

  test "a copied one-behind read retains its own exact input and successor after removal" do
    for namespace <- ["n", :binary.copy("n", 65)] do
      scope = {namespace, "k", "1"}
      {:ok, root, revision} = Commit.new(namespace, "a")
      {forked, %{revisions: [_, right]}} = issue(root, "fork", {:fork, revision, "a"})

      {state, _, _, log} =
        Enum.reduce(1..132, {forked, right, read(forked, scope), []}, fn i,
                                                                         {s, rev, previous, log} ->
          id = <<i::16>>
          command = {:put, rev, copy(previous), id, :exact}
          {next, %{revisions: [rev]} = result} = issue(s, id, command)

          for j <- 1..(i + 1) do
            dot = {namespace, <<1::1>>, j}
            assert DITCSet.contains?(previous, dot) == j <= i - 2
            assert DITCSet.contains?(result.effect, dot) == (j <= i - 2 or j == i)
          end

          {next, rev, read(s, scope), [{id, command, result} | log]}
        end)

      {:ok, record} = Commit.read(state, scope)
      assert map_size(record.live) == 2
      projection = Commit.snapshot(state)
      assert {:ok, cold} = Commit.restore(copy(projection))
      assert {:ok, ^state} = Commit.warm(cold)

      for authority <- [state, cold], {id, cmd, result} <- log do
        assert {:ok, ^authority, ^result} = Commit.retry(authority, "a", id, cmd)
        assert {:ok, ^authority, ^result} = Commit.recover(authority, scope, "a", id)
      end

      {cleared, _} = issue(state, "clear", {:clear, read(state, scope)})

      for {id, cmd, receipt} <- log do
        assert {:ok, ^cleared, ^receipt} = Commit.recover(cleared, scope, "a", id)

        assert {:error, :request_conflict} =
                 Commit.retry(cleared, "a", id, put_elem(cmd, 3, "different"))
      end
    end
  end

  test "same-size read of the opposite sibling does not match the prior supplier" do
    scope = {"n", "k", "1"}
    {:ok, s, rev} = Commit.new("n", "a")
    empty = read(s, scope)
    {s, %{revisions: [rev]}} = issue(s, "a", {:put, rev, empty, "a", :exact})
    {s, %{revisions: [rev], effect: b}} = issue(s, "b", {:put, rev, empty, "b", :exact})
    command = {:put, rev, DITCSet.context(b), "c", :exact}
    {s, receipt} = issue(s, "c", command)
    {s, _} = issue(s, "d", {:clear, read(s, scope)})
    {:ok, cold} = Commit.restore(copy(Commit.snapshot(s)))
    assert {:ok, ^cold, ^receipt} = Commit.retry(cold, "a", "c", command)
    assert {:ok, %{live: live}} = Commit.read(cold, scope)
    assert live == %{}
  end

  test "a same-scope sync between proposal and decision cannot widen a lagged read" do
    scope = {"n", "k", "1"}
    {:ok, s, root} = Commit.new("n", "a")
    {s, %{revisions: [l, r]}} = issue(s, "fork", {:fork, root, "a"})
    empty = read(s, scope)
    {s, %{revisions: [l]}} = issue(s, "one", {:put, l, empty, "one", :exact})
    first = copy(read(s, scope))
    {s, %{revisions: [l]}} = issue(s, "two", {:put, l, empty, "two", :exact})
    cmd = {:put, l, first, "three", :exact}
    {:ok, pending} = Commit.propose(s, "a", "three", cmd)
    other = {"n", "other", "1"}
    {s, %{revisions: [r]}} = issue(s, "void", {:void, r})
    {s, %{revisions: [r]}} = issue(s, "remote", {:put, r, read(s, other), "other", :sparse})
    {:ok, before_sync} = Commit.read(s, scope)
    {s, %{effect: delta}} = issue(s, "late", {:put, r, empty, "right", :sparse})
    # Repair an older materialization from the committed delta.
    stale = %{s | records: Map.put(s.records, scope, before_sync)}
    {:ok, s} = Commit.sync(stale, copy(delta))
    {:ok, next, receipt} = Commit.decide(s, pending)
    assert {:ok, current} = Commit.read(next, scope)
    assert Enum.sort(Map.values(current.live)) == ["right", "three", "two"]
    assert receipt.effect.live == %{{"n", <<>>, 3} => "three"}
    assert DITCSet.contains?(receipt.effect, {"n", <<>>, 1})
    refute DITCSet.contains?(receipt.effect, {"n", <<>>, 2})
    refute DITCSet.contains?(receipt.effect, {"n", <<1::1>>, 3})
    {cleared, _} = issue(next, "clear", {:clear, read(next, scope)})

    for mode <- [:lazy, :eager] do
      {:ok, frozen} = Commit.restore(copy(Commit.snapshot(cleared)), mode)
      assert {:ok, ^frozen, ^receipt} = Commit.retry(frozen, "a", "three", copy(cmd))
      assert {:ok, ^frozen, ^receipt} = Commit.recover(frozen, scope, "a", "three")
    end
  end

  defp copy(term), do: :erlang.binary_to_term(:erlang.term_to_binary(term), [:safe])

  defp issue(s, id, cmd) do
    {:ok, p} = Commit.propose(s, "a", id, cmd)
    {:ok, next, o} = Commit.decide(s, p)
    {next, o}
  end

  defp read(s, scope) do
    {:ok, r} = Commit.read(s, scope)
    DITCSet.context(r)
  end
end
