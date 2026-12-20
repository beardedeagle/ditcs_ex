defmodule DITCSet.ReviewTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Clock, Commit}

  @scope {"n", "workers", "1"}
  @caller "writer"

  defp decide(state, id, command) do
    {:ok, proposal} = Commit.propose(state, @caller, id, command)
    {:ok, committed, outcome} = Commit.decide(state, proposal)
    {committed, outcome}
  end

  defp read(state) do
    {:ok, record} = Commit.read(state, @scope)
    record
  end

  # Crash fixture. The decision, owner revisions and request log survived.
  # Only the record materialization is behind. Keep this in test code.
  defp redo(committed, earlier, id, expected) do
    unapplied = %{committed | records: earlier.records}
    refute read(unapplied) == read(committed)
    assert {:ok, restored, ^expected} = Commit.recover(unapplied, @scope, @caller, id)
    assert read(restored) == read(committed)
    assert restored.owners == committed.owners
    assert restored.serial == committed.serial
    assert restored.requests == committed.requests
    assert {:ok, ^restored, ^expected} = Commit.recover(restored, @scope, @caller, id)
    restored
  end

  test "redo a committed PUT whose record update has not been applied" do
    for mode <- [:exact, :sparse] do
      {:ok, state, root} = Commit.new("n", @caller)
      token = DITCSet.blind(read(state))
      {committed, receipt} = decide(state, "put", {:put, root, token, "8", mode})
      recovered = redo(committed, state, "put", receipt)
      {live, _} = DITCSet.get(read(recovered))
      assert live == %{{"n", <<>>, 1} => "8"}
    end
  end

  test "redo a committed clear without dropping a concurrent sibling" do
    for mode <- [:exact, :sparse] do
      {:ok, state, root} = Commit.new("n", @caller)
      empty = DITCSet.blind(read(state))
      {first, %{revisions: [next]}} = decide(state, "put-1", {:put, root, empty, "8", mode})
      saved = DITCSet.context(read(first))
      {both, _} = decide(first, "put-2", {:put, next, empty, "12", mode})
      {cleared, receipt} = decide(both, "clear", {:clear, saved})
      recovered = redo(cleared, both, "clear", receipt)
      {live, token} = DITCSet.get(read(recovered))
      assert live == %{{"n", <<>>, 2} => "12"}
      assert DITCSet.contains?(token, {"n", <<>>, 1})
    end
  end

  defp writers(0, writer), do: [writer]

  defp writers(depth, writer) do
    {:ok, left, right} = Clock.fork(writer)
    writers(depth - 1, left) ++ writers(depth - 1, right)
  end

  defp advance(writer, 0), do: writer

  defp advance(writer, remaining) do
    {:ok, next, _, _} = Clock.event(writer)
    advance(next, remaining - 1)
  end

  # Eight cells are sufficient to check all 256 height patterns with
  # independent expected heights. No production tree helper builds this oracle.
  @points [<<>>, <<1::3>>, <<1::2>>, <<3::3>>, <<1::1>>, <<5::3>>, <<3::2>>, <<7::3>>]

  test "a full owner fills every low eighth exactly once for all 256 binary patterns" do
    for mask <- 0..255 do
      namespace = "pattern-#{mask}"
      {:ok, root} = Clock.seed(namespace)
      before = for <<(bit::1 <- <<mask::8>>)>>, do: 2 * bit
      [first_height | _] = before
      [first | rest] = Enum.zip_with(writers(3, root), before, &advance/2)

      full =
        Enum.reduce(rest, first, fn next, acc ->
          {:ok, joined} = Clock.join(acc, next)
          joined
        end)

      # Uniform trees grow by one. A nonuniform full tree fills to its maximum.
      target = if mask in [0, 255], do: first_height + 1, else: 2
      leftmost = Enum.find_index(before, &(&1 < target))
      expected_dot = {namespace, Enum.fetch!(@points, leftmost), target}
      assert {:ok, updated, ^expected_dot, ranges} = Clock.event(full)

      actual =
        for {path, low, high} <- ranges,
            index <- 0..7,
            depth = bit_size(path),
            cell = <<index::3>>,
            match?(<<^path::bitstring-size(^depth), _::bitstring>>, cell),
            do: {index, low, high}

      expected =
        for {height, index} <- Enum.with_index(before),
            height < target,
            do: {index, height + 1, target}

      assert Enum.all?(ranges, fn {path, _, _} -> bit_size(path) <= 3 end)

      assert Enum.sort(actual) == expected,
             "incomplete or overlapping footprint for mask #{mask}: #{inspect(ranges)}"

      for index <- 0..7 do
        assert Clock.height(full, <<index::3>>) == Enum.at(before, index)
        assert Clock.height(updated, <<index::3>>) == target
      end
    end
  end
end
