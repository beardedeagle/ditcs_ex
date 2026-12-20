defmodule DITCSet.SnapshotTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Commit, Requests}
  @scope {"n", "k", "i"}

  test "protected retry checks the entire command and never issues or resurrects" do
    {:ok, s, rev} = Commit.new("n", "a")
    first = {:put, rev, context(s), "old", :exact}
    assert {:error, :indeterminate} = Commit.retry(s, "a", "x", first)
    {s, %{revisions: [rev]} = receipt} = issue(s, "x", first)
    clear = {:clear, context(s)}
    {done, removed} = issue(s, "c", clear)

    assert {:ok, ^done, ^receipt} = Commit.retry(done, "a", "x", put_elem(first, 1, rev))
    assert {:ok, ^done, ^removed} = Commit.retry(done, "a", "c", clear)
    assert {:ok, ^done, ^removed} = Commit.retry(%{done | records: s.records}, "a", "c", clear)
    assert {:ok, ^s, ^receipt} = Commit.retry(%{s | records: %{}}, "a", "x", first)
    assert {:error, :indeterminate} = Commit.retry(done, "b", "x", first)
    assert {:error, :indeterminate} = Commit.retry(done, "a", "?", first)
    assert {:error, :invalid_input} = Commit.retry(done, nil, "x", first)
    {:ok, other} = DITCSet.new("n", "k", "j")

    assert {:error, :indeterminate} =
             Commit.retry(done, "a", "x", put_elem(first, 2, DITCSet.context(other)))

    for changed <- [
          put_elem(first, 2, context(s)),
          put_elem(first, 3, "new"),
          put_elem(first, 4, :sparse),
          clear
        ] do
      assert {:error, :request_conflict} = Commit.retry(done, "a", "x", changed)
    end
  end

  test "the authoritative winner supplies the dot even for an identical PUT fingerprint" do
    {:ok, s, rev} = Commit.new("n", "a")
    {s, %{revisions: [l, r]}} = issue(s, "fork", {:fork, rev, "a"})
    cmd = {:put, l, context(s), "same", :sparse}
    {winner, receipt} = issue(s, "id", put_elem(cmd, 1, r))
    assert {:ok, ^winner, ^receipt} = Commit.retry(winner, "a", "id", cmd)
    assert receipt.effect.live == %{{"n", <<1::1>>, 1} => "same"}
  end

  test "checkpoint suppliers rebuild joined blind history across clears and sparse writes" do
    for mode <- [:exact, :mixed] do
      {s, rev, log} = ledger(mode)
      image = Commit.snapshot(s)
      assert :erlang.external_size(image) < :erlang.external_size(s)
      copy = :erlang.binary_to_term(:erlang.term_to_binary(image), [:safe])
      assert {:ok, ^s} = Commit.restore(copy, :eager)
      assert {:ok, cold} = Commit.restore(copy)
      assert {:ok, ^s} = Commit.warm(cold)
      assert Commit.snapshot(cold) == image
      assert cold.requests == s.requests
      assert cold.owners == s.owners

      for restored <- [cold, s] do
        for {id, cmd, receipt} <- log do
          assert {:ok, ^restored, ^receipt} = Commit.retry(restored, "a", id, cmd)
          assert {:ok, ^restored, ^receipt} = Commit.recover(restored, @scope, "a", id)
        end

        {_, cmd, _} = Enum.at(log, -3)

        broken = %{
          restored
          | requests: Map.delete(restored.requests, Requests.storage_key({@scope, "a", <<2>>}))
        }

        assert {:error, :indeterminate} = Commit.retry(broken, "a", <<97>>, cmd)
        assert {:error, :indeterminate} = Commit.restore(Commit.snapshot(broken), :eager)
      end

      cmd = {:put, rev, context(s), "after", :exact}
      {expected, receipt} = issue(s, "next", cmd)
      {next, ^receipt} = issue(cold, "next", cmd)
      assert {:ok, ^expected} = Commit.warm(next)
      assert next.requests == expected.requests
    end

    assert {:error, :indeterminate} = Commit.restore({:unknown, %{}})
  end

  test "restore rejects missing heads, checkpoint suppliers and truncated evidence" do
    {s, _, _} = ledger(:exact)
    {tag, n, cold} = Commit.snapshot(s)
    {head, _, _, _, _, prefix} = cold.heads[@scope]
    assert map_size(prefix) > 0

    for mode <- [:lazy, :eager] do
      assert {:error, :indeterminate} = Commit.restore({tag, n + 1, cold}, mode)
      assert {:error, :indeterminate} = Commit.restore({tag, n, s}, mode)

      for key <- [head | Map.keys(prefix)] do
        broken = %{cold | requests: Map.delete(cold.requests, key)}
        assert {:error, :indeterminate} = Commit.restore({tag, n - 1, broken}, mode)
      end
    end
  end

  test "repeated lazy restarts keep the linked head, original receipts and fencing" do
    {:ok, s, root} = Commit.new("n", "a")

    for every <- [32, 128] do
      {live, restored, _, log} =
        Enum.reduce(1..257, {s, s, root, []}, fn i, {live, cold, rev, log} ->
          id = <<i::32, 0::448>>
          cmd = {:put, rev, context(live), <<i::16>>, :exact}
          {next, %{revisions: [r]} = receipt} = issue(live, id, cmd)
          {advanced, ^receipt} = issue(cold, id, cmd)
          assert next.requests == advanced.requests

          copy =
            if rem(i, every) == 0 do
              {:ok, copy} = Commit.restore(Commit.snapshot(advanced))
              assert {:ok, ^next} = Commit.warm(copy)
              copy
            else
              advanced
            end

          {next, copy, r, [{id, cmd, receipt} | log]}
        end)

      assert {:ok, ^live} = Commit.warm(restored)
      assert {:error, :stale} = Commit.propose(restored, "a", "new", {:void, root})

      for {id, cmd, outcome} <- log do
        assert {:ok, ^restored, ^outcome} = Commit.retry(restored, "a", id, cmd)
      end
    end
  end

  test "direct sparse and ownership receipts survive a snapshot with no linked head" do
    {:ok, s, root} = Commit.new("n", "a")
    put = {:put, root, context(s), "v", :sparse}
    {s, %{revisions: [r]} = receipt} = issue(s, "put", put)
    fork = {:fork, r, "b"}
    {s, split} = issue(s, "fork", fork)
    assert s.heads == %{}
    assert {:ok, ^s} = Commit.restore(Commit.snapshot(s))
    assert {:ok, ^s, ^receipt} = Commit.retry(s, "a", "put", put)
    assert {:ok, ^s, ^split} = Commit.retry(s, "a", "fork", fork)
    assert {:error, :request_conflict} = Commit.retry(s, "a", "fork", {:fork, r, "c"})
    assert {:error, :stale} = Commit.propose(s, "a", "fork2", fork)
  end

  defp ledger(mode) do
    {:ok, s, r} = Commit.new("n", "a")

    {log, {s, r}} =
      Enum.map_reduce(1..99, {s, r}, fn i, {s, r} ->
        c = context(s)

        cmd =
          cond do
            i in [31, 47, 63, 95] ->
              {:put, r, %{c | history: %DITCSet.History{}}, "blind", :exact}

            i == 32 ->
              {:clear, c}

            mode == :mixed and rem(i, 3) == 0 ->
              {:put, r, c, <<i>>, :sparse}

            true ->
              {:put, r, c, <<i>>, :exact}
          end

        {t, o} = issue(s, <<i>>, cmd)
        {{<<i>>, cmd, o}, {t, List.first(o.revisions, r)}}
      end)

    {s, r, log}
  end

  defp context(s) do
    {:ok, r} = Commit.read(s, @scope)
    DITCSet.context(r)
  end

  defp issue(s, id, cmd) do
    {:ok, p} = Commit.propose(s, "a", id, cmd)
    {:ok, t, o} = Commit.decide(s, p)
    {t, o}
  end
end
