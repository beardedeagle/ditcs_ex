defmodule DITCSet.CodecIndexTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Clock, Codec, History, Positions}
  import Bitwise

  test "every eighth-grid subset preserves the exact position index across heights" do
    points = [<<>>, <<1::3>>, <<1::2>>, <<3::3>>, <<1::1>>, <<5::3>>, <<3::2>>, <<7::3>>]

    for mask <- 0..255 do
      dots =
        for {x, index} <- Enum.with_index(points),
            (mask &&& 1 <<< index) != 0,
            h <- Enum.uniq([1, 2 + rem(index, 3)]),
            do: {"n", x, h}

      check_token("n", dots)
    end
  end

  test "canonical points can differ by only the final bit of a deep dyadic cell" do
    ns = :binary.copy("n", 65)

    points = [
      <<>>,
      <<1::512>>,
      <<1::511>>,
      <<3::512>>,
      <<1::1>>,
      <<1::1, 1::511>>,
      <<1::1, 1::510>>,
      <<1::1, 3::511>>
    ]

    check_token(ns, for(x <- points, h <- [1, 128, 16_384], do: {ns, x, h}))
  end

  test "ordered groups split after long runs of either bit, including an inline endpoint" do
    for depth <- [1, 63, 128, 256, 507], prefix <- [1, (1 <<< depth) - 1] do
      parent = <<prefix::size(depth)>>

      children =
        for suffix <- 1..31//2, suffix != 15, do: <<parent::bitstring, suffix::5>>

      check_token("n", for(point <- [parent | children], do: {"n", point, 1}))
    end
  end

  test "forked records survive decoding and subsequent partial clears" do
    {:ok, root} = Clock.seed("n")
    {:ok, empty} = DITCSet.new("n", "k", "1")

    leaves =
      Enum.reduce(1..7, [root], fn _, owners ->
        Enum.flat_map(owners, fn owner ->
          {:ok, left, right} = Clock.fork(owner)
          [left, right]
        end)
      end)

    record =
      Enum.reduce(leaves, empty, fn owner, current ->
        {:ok, owner, current, _} = DITCSet.put(owner, current, DITCSet.blind(current), "first")
        {:ok, _, current, _} = DITCSet.put(owner, current, DITCSet.blind(current), "second")
        current
      end)

    decoded = cycle(record, :record)
    scope = record.scope
    half = Enum.filter(Map.keys(record.live), fn {_, _, h} -> h == 1 end)

    token = %DITCSet.Token{
      scope: scope,
      history: History.with_cloud(%History{}, MapSet.new(half))
    }

    {:ok, result, _} = DITCSet.clear(decoded, cycle(token, :token))
    assert result.live == Map.drop(record.live, half)
    assert cycle(result, :record) == result
  end

  defp check_token(ns, dots) do
    cloud = MapSet.new(dots, &History.key/1)
    expected = Positions.new(cloud)
    h = %History{cloud: cloud, positions: expected}
    token = %DITCSet.Token{scope: {ns, "k", "1"}, history: h}
    assert cycle(token, :token).history.positions == expected
  end

  defp cycle(data, purpose) do
    scope = DITCSet.scope(data)
    {:ok, b} = Codec.encode(data)

    {:ok, decoded} = Codec.decode(b, scope, purpose, fn ^b, ^scope, ^purpose -> :ok end)
    assert decoded == data
    assert {:ok, ^b} = Codec.encode(decoded)
    decoded
  end
end
