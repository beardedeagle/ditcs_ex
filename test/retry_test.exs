defmodule DITCSet.RetryTest do
  use ExUnit.Case, async: true

  alias DITCSet.{Codec, Commit}

  @scope {"round-two", "workers", "1"}

  setup do
    {:ok, state, root} = Commit.new("round-two", "alice")
    %{state: state, root: root}
  end

  test "equally sized read histories distinguish competing requests at decision", %{
    state: state,
    root: root
  } do
    blind = context(state)
    {first, left} = commit(state, "left", {:put, root, blind, "x", :exact})
    [revision] = left.revisions
    {both, right} = commit(first, "right", {:put, revision, blind, "x", :exact})
    [current] = right.revisions

    # Each single-delta replica has read exactly one distinct sibling.
    left_only = detached(DITCSet.context(left.effect))
    right_only = detached(DITCSet.context(right.effect))
    refute left_only == right_only
    command = {:put, current, left_only, "y", :exact}
    other = {:put, current, right_only, "y", :exact}
    pending = stage(both, "race", other)
    {winner, receipt} = commit(both, "race", command)
    retry = stage(winner, "race", command)
    assert {:error, :request_conflict} = Commit.decide(winner, pending)
    assert {:error, :request_conflict} = Commit.propose(winner, "alice", "race", other)
    assert {:ok, ^winner, ^receipt} = Commit.decide(winner, retry)

    # Negative controls. A retry ticket cannot substitute for authoritative
    # evidence. Model a missing decision and an alternative winner separately.
    assert {:error, :indeterminate} = Commit.decide(both, retry)
    {:ok, alternate, _} = Commit.decide(both, pending)
    assert {:error, :request_conflict} = Commit.decide(alternate, retry)
  end

  test "a staged retry outlives handoff without reviving its writer or value", %{
    state: state,
    root: root
  } do
    command = {:put, root, context(state), "old", :exact}
    {accepted, receipt} = commit(state, "shared", command)
    [revision] = receipt.revisions
    retry = stage(accepted, "shared", command)
    stale = stage(accepted, "other", {:put, revision, context(accepted), "late", :exact})
    {moved, transfer} = commit(accepted, "transfer", {:transfer, revision, "bob"})
    [bob_revision] = transfer.revisions

    # Same request ID and scope, different caller.
    replacement = {:put, bob_revision, context(moved), "new", :exact}
    {:ok, proposal} = Commit.propose(moved, "bob", "shared", replacement)
    {:ok, final, bob_receipt} = Commit.decide(moved, proposal)
    assert {:ok, ^final, ^receipt} = Commit.decide(final, retry)
    assert {:ok, ^final, ^bob_receipt} = Commit.recover(final, @scope, "bob", "shared")
    assert {:error, :stale} = Commit.decide(final, stale)
    assert {:error, :stale} = Commit.peek(final, revision)
    assert values(final) == ["new"]
  end

  test "detached retries reproduce every receipt after resolution, clears and restore", %{
    state: state,
    root: root
  } do
    blind = context(state)

    {history, {final, current}} =
      Enum.map_reduce(1..96, {state, root}, fn index, {state, revision} ->
        id = <<index::16>>
        command = operation(index, revision, context(state), blind)
        {next, receipt} = commit(state, id, command)
        {{id, command, receipt}, {next, List.first(receipt.revisions, revision)}}
      end)

    # Only this locally generated, same-build snapshot goes through ETF.
    restored = :erlang.binary_to_term(:erlang.term_to_binary(final), [:safe])
    assert values(restored) == []

    for {id, command, receipt} <- Enum.reverse(history) do
      copy = retry_command(command, current)
      assert {:ok, ^restored, ^receipt} = Commit.recover(restored, @scope, "alice", id)
      assert {:ok, ^restored, ^receipt} = Commit.decide(restored, stage(restored, id, copy))

      assert {:error, :request_conflict} =
               Commit.propose(restored, "alice", id, changed(copy, blind))
    end
  end

  test "a retry follows the committed dot and revision even with an identical command", %{
    state: s,
    root: root
  } do
    {forked, %{revisions: [a, b]}} = commit(s, "fork", {:fork, root, "alice"})
    cmd = {:put, a, context(s), "x", :exact}
    {first, x} = commit(forked, "same", cmd)
    {other, y} = commit(forked, "same", put_elem(cmd, 1, b))
    refute x == y
    retry = stage(first, "same", cmd)
    assert {:ok, ^other, ^y} = Commit.decide(other, retry)

    assert DITCSet.Adapter.conflict_keys(retry) ==
             MapSet.new([{:request, "round-two", {@scope, "alice", "same"}}, {:record, @scope}])
  end

  test "losing the head cache preserves receipts, a missing parent fences the staged retry", %{
    state: state,
    root: root
  } do
    {saved, {s, _}} =
      Enum.map_reduce(1..70, {state, root}, fn i, {s, rev} ->
        cmd = {:put, rev, context(s), <<i>>, :exact}
        {next, %{revisions: [r]} = receipt} = commit(s, <<i>>, cmd)
        {{cmd, receipt}, {next, r}}
      end)

    cold = :erlang.binary_to_term(:erlang.term_to_binary(%{s | heads: %{}}), [:safe])

    for {{cmd, receipt}, i} <- Enum.with_index(saved, 1) do
      assert {:ok, ^cold, ^receipt} = Commit.recover(cold, @scope, "alice", <<i>>)
      assert {:ok, ^cold, ^receipt} = Commit.decide(cold, stage(cold, <<i>>, cmd))
    end

    {cmd, _} = Enum.at(saved, 65)
    ticket = stage(s, <<66>>, cmd)

    broken = %{
      s
      | requests: Map.delete(s.requests, DITCSet.Requests.storage_key({@scope, "alice", <<9>>}))
    }

    assert {:error, :indeterminate} = Commit.decide(broken, ticket)
    assert {:error, :indeterminate} = Commit.recover(broken, @scope, "alice", <<66>>)
  end

  test "a checkpoint cannot supply another caller's history for the same ID", %{
    state: s,
    root: root
  } do
    {s, %{revisions: [rev]}} = commit(s, "seed", {:put, root, context(s), "seed", :exact})
    {:ok, proposal} = Commit.propose(s, "bob", "shared", {:clear, context(s)})
    {:ok, s, _} = Commit.decide(s, proposal)
    command = {:put, rev, context(s), "first", :exact}
    {s, %{revisions: [rev]} = first} = commit(s, "first", command)

    # The checkpoint at 32 gets its history from Alice's request 31.
    {s, _} =
      Enum.reduce(4..33, {s, rev}, fn i, {s, rev} ->
        id = if i == 31, do: "shared", else: <<i>>
        {s, %{revisions: [next]}} = commit(s, id, {:put, rev, context(s), <<i>>, :exact})
        {s, next}
      end)

    assert {:ok, ^s, ^first} = Commit.recover(s, @scope, "alice", "first")
    assert {:ok, ^s, ^first} = Commit.decide(s, stage(s, "first", command))
    # Also exercise checkpoint lookup when there is no retained lineage proof.
    s = %{s | lineage: nil}
    assert {:ok, ^s, ^first} = Commit.recover(s, @scope, "alice", "first")
    assert {:ok, ^s, ^first} = Commit.decide(s, stage(s, "first", command))
  end

  test "blind receipts stay blind even when the subsequent resolution uses both dots", %{
    state: s,
    root: rev
  } do
    empty = context(s)
    {one, %{revisions: [rev]} = x} = commit(s, "x", {:put, rev, empty, "one", :exact})
    {two, %{revisions: [rev]} = y} = commit(one, "y", {:put, rev, empty, "two", :exact})
    {three, z} = commit(two, "z", {:put, rev, context(two), "resolved", :sparse})
    {done, clear} = commit(three, "clear", {:clear, context(three)})
    saved = %{done | heads: %{}, records: %{}}

    restored =
      Enum.reduce([{"clear", clear}, {"x", x}, {"z", z}, {"y", y}], saved, fn {id, receipt},
                                                                              acc ->
        assert {:ok, next, ^receipt} = Commit.recover(acc, @scope, "alice", id)
        next
      end)

    assert restored.records == done.records
    assert values(restored) == []
  end

  test "the private retry is independent of other decisions", %{state: s, root: root} do
    command = {:put, root, context(s), "original", :exact}
    {s, %{revisions: [r]} = receipt} = commit(s, "id", command)
    before = stage(s, "id", command)
    {:ok, other} = Commit.read(s, {"round-two", "other", "1"})
    marker = :binary.copy("unrelated payload", 512)
    {s, %{revisions: [r]}} = commit(s, "id", {:put, r, DITCSet.context(other), marker, :exact})
    {s, _} = commit(s, "later", {:put, r, context(s), "later", :sparse})
    retry = stage(s, "id", command)
    assert {:ok, ^s, ^receipt} = Commit.decide(s, retry)
    assert :binary.match(:erlang.term_to_binary(retry), marker) == :nomatch
    assert retry == before
  end

  test "an identical child row does not establish its parent context", %{state: s, root: root} do
    # Two possible histories. Swap a void and a handoff around the first PUT.
    a = possible_log(s, root, :void, :transfer)
    b = possible_log(s, root, :transfer, :void)
    assert a.parent.revisions == b.parent.revisions
    refute a.parent.effect == b.parent.effect
    assert a.child.effect.live == b.child.effect.live

    for {source, winner} <- [{a, b}, {b, a}] do
      %{state: state, parent: parent} = winner
      assert {:ok, ^state, ^parent} = Commit.decide(state, source.first)
      assert {:error, :request_conflict} = Commit.decide(state, source.second)
    end
  end

  test "detached and cold retry on either side of each doubling", %{state: s, root: root} do
    Enum.reduce(1..2049, {s, root, %{}}, fn i, {s, rev, saved} ->
      id = <<i::16>>
      cmd = {:put, rev, context(s), id, :exact}
      {s, %{revisions: [r]} = receipt} = commit(s, id, cmd)

      saved =
        if i in [123, 255, 256, 511, 512, 637, 1023, 1024, 2047, 2048],
          do: Map.put(saved, id, {put_elem(cmd, 2, detached(elem(cmd, 2))), receipt}),
          else: saved

      if i in [255, 256, 257, 1023, 1024, 1025, 2047, 2048, 2049] do
        copy = :erlang.binary_to_term(:erlang.term_to_binary(s), [:safe])

        for state <- [copy, %{copy | heads: %{}}], {request, {command, outcome}} <- saved do
          assert {:ok, ^state, ^outcome} = Commit.recover(state, @scope, "alice", request)
          ticket = stage(state, request, command)
          assert {:ok, ^state, ^outcome} = Commit.decide(state, ticket)
        end
      end

      {s, r, saved}
    end)
  end

  test "binary field boundaries, empty keys and large tuple keys stay distinct", %{state: s} do
    # These tuples would alias if key, incarnation, caller and ID were concatenated.
    small = [
      {"a", "b", "c", "d"},
      {"ab", "", "c", "d"},
      {"a", "b", "cd", ""},
      {"a", "bc", "", "d"}
    ]

    fields = small ++ for n <- [49, 50, 51, 255, 256], do: {"", "", "", :binary.copy(<<0>>, n)}

    {rows, state} =
      Enum.map_reduce(fields, s, fn {k, i, caller, id}, s ->
        scope = {"round-two", k, i}
        {:ok, r} = Commit.read(s, scope)
        {:ok, p} = Commit.propose(s, caller, id, {:clear, DITCSet.context(r)})
        {:ok, next, o} = Commit.decide(s, p)
        {{scope, caller, id, o}, next}
      end)

    assert map_size(state.requests) == length(fields)

    for {scope, c, id, o} <- rows do
      assert {:ok, ^state, ^o} = Commit.recover(state, scope, c, id)
    end
  end

  defp possible_log(s, root, first, second) do
    {s, %{revisions: [r]}} = commit(s, "a", change(first, root))
    x = {:put, r, context(s), "x", :exact}
    {s, %{revisions: [r]} = parent} = commit(s, "x", x)
    {s, %{revisions: [r]}} = commit(s, "b", change(second, r))
    y = {:put, r, context(s), "y", :exact}
    {s, child} = commit(s, "y", y)
    {s, _} = commit(s, "later", {:clear, context(s)})
    %{state: s, parent: parent, child: child, first: stage(s, "x", x), second: stage(s, "y", y)}
  end

  defp change(:void, r), do: {:void, r}
  defp change(:transfer, r), do: {:transfer, r, "alice"}

  defp operation(index, revision, token, blind) do
    case rem(index, 8) do
      0 -> {:clear, token}
      2 -> {:put, revision, token, "x", :sparse}
      4 -> {:put, revision, blind, "x", :exact}
      _ -> {:put, revision, token, "x", :exact}
    end
  end

  defp retry_command({:clear, token}, _), do: {:clear, detached(token)}

  defp retry_command({:put, _, token, value, mode}, current),
    do: {:put, current, detached(token), value, mode}

  defp changed({:clear, _}, blind), do: {:clear, blind}
  defp changed({:put, revision, token, _, mode}, _), do: {:put, revision, token, "y", mode}

  defp detached(token) do
    {:ok, bytes} = Codec.encode(token)
    {:ok, copy} = Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)
    copy
  end

  defp stage(state, id, command) do
    {:ok, proposal} = Commit.propose(state, "alice", id, command)
    proposal
  end

  defp commit(state, id, command) do
    {:ok, next, receipt} = Commit.decide(state, stage(state, id, command))
    {next, receipt}
  end

  defp context(state) do
    {:ok, record} = Commit.read(state, @scope)
    DITCSet.context(record)
  end

  defp values(state) do
    {:ok, record} = Commit.read(state, @scope)
    {live, _} = DITCSet.get(record)
    Map.values(live)
  end
end
