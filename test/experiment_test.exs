defmodule ExperimentTest do
  use ExUnit.Case, async: true

  # Sections 23–24 only. The two columns are independent physical cells.
  defp bound(physical, base, rows), do: min(physical, max(base, Enum.min(rows)))

  test "a point bound permits a gap but says nothing about another point or older missing writes" do
    for last <- 0..5, bound <- last..8 do
      covered = MapSet.new((bound + 1)..9)
      assert MapSet.member?(covered, 9)
      refute MapSet.member?(covered, last)
      refute MapSet.member?(covered, 10)
    end

    issued = Enum.with_index(~w(X Y Z Y X), 5)
    prior = for {"X", h} <- issued, h < 9, do: h
    assert Enum.max(prior) == 5
    assert Enum.all?(prior, &(&1 not in 6..9))
    # A neighboring witness at height seven would be swallowed by cell-wide promotion.
    assert 7 in 6..9
    refute 4 in 6..9
  end

  test "restart, collision, fork and retirement bounds fail if evidence is dropped" do
    for physical <- 0..9,
        previous <- 0..physical,
        base <- 0..physical,
        table <- 0..12,
        max(base, table) >= previous do
      safe = bound(physical, base, [table, table + 4])
      assert previous <= safe and safe <= physical
      assert bound(physical, physical, [0, 0]) >= previous
    end

    left = {0, 0}
    right = {5, 0}
    {lb, lt} = left
    {rb, rt} = right
    assert bound(5, max(lb, rb), [max(lt, rt)]) == 5
    assert bound(5, lb, [max(lt, rt)]) < 5
    assert bound(5, 0, [0]) < 5
    # Each child must inherit the relevant parent summary.
    for _side <- [:left, :right] do
      assert bound(8, 0, [5, 8]) == 5
      assert bound(8, 0, [0, 8]) < 5
    end
  end
end
