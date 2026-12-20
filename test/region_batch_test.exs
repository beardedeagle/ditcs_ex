defmodule DITCSet.RegionBatchTest do
  use ExUnit.Case, async: true
  alias DITCSet.Region

  test "fixed-size deliveries do not repack a growing cover on every replay" do
    for width <- [8, 9, 17, 129] do
      small = replay(1152, width)
      large = replay(4608, width)
      assert large < 8 * small, "replay at width #{width} grew from #{small} to #{large}"
    end
  end

  test "sparse edits and bridges agree with an independent union of heights" do
    old = Enum.to_list(4..8192//4)
    existing = Region.from_entries(0, old)

    for count <- [8, 9, 127, 128, 129, 256, 257], width <- [0, 2, 6] do
      runs = for i <- 1..count, do: {16 * i - 2, 16 * i - 2 + width}
      verify(existing, old, Region.leaf(0, runs))
      verify(existing, old, Region.leaf(3, runs))
    end

    verify(existing, old, Region.leaf(0, [{7, 8100}, {8193, 8200}]))
    verify(existing, old, Region.leaf(8099, [{8101, 8103}, {8300, 8301}]))
  end

  test "a late bridge falls back without losing an earlier insertion or erasure" do
    old = Enum.to_list(4..1024//4)
    existing = Region.from_entries(0, old)
    verify(existing, old, Region.leaf(0, [{2, 2}, {10, 900}]))

    mask = Region.leaf(0, [{4, 4}, {10, 900}])
    sibling = {existing, {0, []}}
    result = Region.union(sibling, mask)
    assert result == Region.union(mask, sibling)
    assert {^mask, remaining, {0, []}} = result
    assert heights(remaining) == MapSet.difference(MapSet.new(old), heights(mask))
  end

  defp verify(existing, old, delta) do
    merged = Region.union(existing, delta)
    assert ^merged = Region.union(delta, existing)
    assert ^merged = Region.union(merged, delta)
    assert heights(merged) == MapSet.union(MapSet.new(old), heights(delta))
    assert Region.leaf(elem(merged, 0), Region.runs(merged)) == merged
  end

  defp heights(cover) do
    for {lo, hi} <- Region.intervals(cover), h <- lo..hi, into: MapSet.new(), do: h
  end

  defp replay(size, width) do
    entries = Enum.to_list(2..(size * 2)//2)
    cover = Region.from_entries(0, entries)
    packets = entries |> Enum.chunk_every(width) |> Enum.map(&Region.from_entries(0, &1))
    assert ^cover = Enum.reduce(packets, {0, []}, &Region.union/2)
    assert ^cover = Enum.reduce(Enum.reverse(packets), {0, []}, &Region.union/2)
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)
    result = Enum.reduce(packets, cover, &Region.union/2)
    {:reductions, after_run} = Process.info(self(), :reductions)
    assert result == cover
    after_run - before
  end
end
