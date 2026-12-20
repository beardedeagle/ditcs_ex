defmodule DITCSet.SiblingBatchTest do
  use ExUnit.Case, async: false
  alias DITCSet.Region
  @empty {0, []}

  test "catch-up and replay can promote several runs without copying every sibling" do
    for width <- [2, 9, 33] do
      small = catchup(512, width)
      large = catchup(2048, width)
      assert large < 9 * small
    end
  end

  test "a scattered change only lifts heights covered across both children" do
    odd = Region.from_entries(0, Enum.to_list(3..4100//4))
    even = Region.from_entries(0, Enum.to_list(4..4100//4))
    old = {odd, even}
    delta = {{{0, [{4, 4}]}, {0, [{8, 8}]}}, Region.leaf(0, [{3, 3}, {7, 7}])}
    joined = Region.union(old, delta)
    assert joined == Region.union(delta, old)
    assert Region.intervals(Region.cover(joined)) == [{3, 3}, {7, 7}]

    for p <- [<<>>, <<1::2>>, <<1::1>>, <<3::2>>], h <- 1..4101 do
      expected = Region.contains?(old, p, h) or Region.contains?(delta, p, h)
      assert Region.contains?(joined, p, h) == expected
    end
  end

  defp catchup(size, width) do
    left = Enum.to_list(2..(size * 4)//4)
    right = Enum.to_list(4..(size * 4)//4)
    l = Region.from_entries(0, left)
    r = Region.from_entries(0, right)
    packets = Enum.map(Enum.chunk_every(left, width), &{@empty, Region.from_entries(0, &1)})
    expected = {l, @empty, r}
    assert Enum.reduce(packets, {l, r}, &Region.union/2) == expected
    :erlang.garbage_collect()
    {:reductions, initial} = Process.info(self(), :reductions)
    result = Enum.reduce(packets, {l, r}, &Region.union/2)
    {:reductions, final} = Process.info(self(), :reductions)
    assert result == expected
    final - initial
  end
end
