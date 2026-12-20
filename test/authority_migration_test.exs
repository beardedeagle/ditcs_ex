defmodule DITCSet.AuthorityMigrationTest do
  use ExUnit.Case, async: true

  alias DITCSet.{Clock, Commit}

  defp decide(state, operation) do
    id = <<map_size(state.requests)::32>>
    {:ok, proposal} = Commit.propose(state, "w", id, operation)
    {:ok, next, outcome} = Commit.decide(state, proposal)
    {next, outcome}
  end

  defp issued(depth, side) do
    {:ok, seed, root} = Commit.new("n", "w")

    {owners, cell} =
      Enum.reduce(1..depth, {seed, root}, fn _, {state, revision} ->
        {next, outcome} = decide(state, {:fork, revision, "w"})
        {next, Enum.at(outcome.revisions, side)}
      end)

    {first, %{revisions: [revision]}} = decide(owners, {:void, cell})
    {first, revision}
  end

  # The cold v1 writer stored full events and uncompressed fork receipts.
  defp cold(state, rev, transform) do
    owners =
      Map.update!(state.owners, rev, fn {holder, clock, generation} ->
        {holder, %{clock | tree: transform.(clock)}, generation}
      end)

    old =
      state
      |> Map.take([:__struct__, :namespace, :serial, :heads, :records, :requests])
      |> Map.merge(%{owners: owners, checkpoints: %{}, received: %{}})

    {:ditcset_snapshot_v1, map_size(state.requests), old}
  end

  defp restore(image, mode) do
    bytes = :erlang.term_to_binary(image)
    Commit.restore(:erlang.binary_to_term(bytes, [:safe]), mode)
  end

  test "materialized single-cell rights can resume, issue and restore again" do
    for depth <- [16, 17, 64], side <- [0, 1], mode <- [:lazy, :eager] do
      {state, rev} = issued(depth, side)
      image = cold(state, rev, &Clock.peek(&1).tree)
      assert {:ok, restored} = restore(image, mode)
      assert restored.owners === state.owners
      {next, %{revisions: [child], effect: {:void, {_, _, 2}}}} = decide(restored, {:void, rev})
      assert {:ok, reloaded} = restore(Commit.snapshot(next), mode)
      assert reloaded.owners === next.owners
      assert {:error, :stale} = Commit.peek(reloaded, rev)
      {_, %{effect: {:void, {_, _, 3}}}} = decide(reloaded, {:void, child})
    end
  end

  test "only a matching full history, path, point and height permit a later focus base" do
    {first, rev} = issued(17, 0)
    {second, %{revisions: [next]}} = decide(first, {:void, rev})
    {:ok, %{tree: complete}} = Commit.peek(second, next)
    {_, %{tree: {:focus, path, point, _, 2}}, _} = second.owners[next]
    later = {:focus, path, point, complete, 2}

    for mode <- [:lazy, :eager] do
      assert {:ok, restored} = restore(cold(second, next, fn _ -> later end), mode)
      assert restored.owners === second.owners

      for bad <- [
            0,
            put_elem(later, 1, <<>>),
            put_elem(later, 2, <<1::1>>),
            put_elem(later, 3, 1),
            put_elem(later, 4, 3)
          ] do
        assert {:error, :indeterminate} = restore(cold(second, next, fn _ -> bad end), mode)
      end
    end
  end
end
