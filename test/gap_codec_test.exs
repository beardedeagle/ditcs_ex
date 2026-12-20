defmodule GapCodecTest do
  use ExUnit.Case, async: true

  alias DITCSet, as: D
  alias DITCSet.Codec

  @scope {"n", "k", "i"}
  @header <<1, 1, ?n, 1, ?k, 1, ?i>>
  @token <<5, 2, 1, ?n, 1, ?k, 1, ?i>>
  @cap 1_048_576

  test "an expanded staircase fits again after both previous encodings overflow" do
    for {depth, size} <- [{126, 1_048_451}, {127, 1_048_449}, {192, 1_048_319}, {512, 1_047_679}] do
      # The deepest tip contains exactly the even heights. The cleared right
      # siblings have prefixes that would all be punctured by full factoring.
      spine = :binary.copy(<<1>>, depth)
      tip = [0, 0, uint(depth), for(i <- 1..depth, do: [uint(2 * i), uint(2 * i)])]
      siblings = for i <- 1..depth, do: [0, uint(2 * depth + i), 0]
      compact = [0, 0, uint(depth), :binary.copy(<<1, 1>>, depth)]
      value = :binary.copy("v", size - 16 - :erlang.iolist_size([spine, compact, siblings]))
      binding = [0, 1, 0, uint(2 * depth), uint(byte_size(value)), value]
      left = read([2, @header, spine, tip, :binary.copy(<<0, 0, 0>>, depth), binding])
      right = read([2, @header, spine, 0, 0, 0, siblings, 0, 0])
      assert :erlang.iolist_size([2, @header, spine, tip, siblings, binding]) == @cap + 1
      packet = IO.iodata_to_binary([5, @header, spine, compact, siblings, binding])
      assert byte_size(packet) == size

      for {a, b} <- [{left, right}, {right, left}] do
        assert {:ok, merged} = D.sync(a, b)
        assert {:ok, ^packet} = Codec.encode(merged)
      end

      decoded = read(packet)
      {live, token} = D.get(decoded)
      assert live == %{{"n", <<>>, 2 * depth} => value}
      refute D.contains?(decoded, {"n", <<>>, 1})
      assert D.contains?(decoded, {"n", <<>>, 2})
      assert D.contains?(decoded, {"n", <<1::1>>, 3 * depth})
      assert {:ok, <<2, _::binary>>} = Codec.encode(token)
      {:ok, cleared, _} = D.clear(decoded, token)
      assert {:ok, ^cleared} = D.sync(cleared, decoded)
    end
  end

  test "v2 wins at equality and gap encoding preserves nonunit intervals through the byte cap" do
    # Prefix 3, holes 4..129 and 132, with live height 133.
    expanded = <<0, 3, 2, 130, 1, 131, 1, 133, 1, 133, 1>>
    gaps = <<0, 3, 2, 126, 2, 1, 1>>
    at_limit = @cap - 16 - byte_size(expanded)
    exact = packet(2, expanded, at_limit)
    assert byte_size(exact) == @cap
    record = read(exact)
    assert {:ok, ^exact} = Codec.encode(record)
    reject(packet(5, gaps, at_limit), :malformed)

    for extra <- [1, 4] do
      bytes = packet(5, gaps, at_limit + extra)
      assert byte_size(bytes) == @cap - 4 + extra
      decoded = read(bytes, :delta)
      assert {:ok, ^bytes} = Codec.encode(decoded)

      for h <- [3, 4, 129, 130, 131, 132, 133, 134] do
        assert D.contains?(decoded, {"n", <<>>, h}) == h in [3, 130, 131, 133]
      end

      assert {:error, :untrusted} =
               Codec.decode(bytes, @scope, :delta, fn ^bytes, @scope, :delta -> :deny end)
    end

    reject(packet(5, gaps, at_limit + 5), :limit)
    oversized = %{record | live: %{{"n", <<>>, 133} => :binary.copy("v", at_limit + 5)}}
    assert {:error, :limit} = Codec.encode(oversized)
  end

  test "a shorter v5 packet is noncanonical when the complete v4 packet also fits" do
    # Both leaves cover 129, 131 and 133. The right also covers 134.
    tree = <<1, 0, 0, 3, 128, 1, 1, 1, 1, 1, 1, 0, 0, 3, 128, 1, 1, 1, 1, 1, 2>>
    shared = <<2, 0, 3, 129, 1, 129, 1, 131, 1, 131, 1, 133, 1, 133, 1>>
    factored = <<shared::binary, 0, 0, 0, 0, 0, 1, 134, 1, 134, 1>>
    size = @cap - 16 - byte_size(factored)
    canonical = packet(4, factored, size)
    assert {:ok, ^canonical} = Codec.encode(read(canonical))
    reject(packet(5, tree, size), :malformed)
  end

  test "token selection counts its own header and excludes missing heights" do
    key = :binary.copy("k", @cap - 18)
    scope = {"n", key, "i"}

    packet = token_packet(key, <<0, 3, 2, 126, 2, 1, 1>>, [])

    assert byte_size(packet) == @cap - 1

    assert {:ok, token} =
             Codec.decode(packet, scope, :token, fn ^packet, ^scope, :token -> :ok end)

    assert {:ok, ^packet} = Codec.encode(token)
    refute D.contains?(token, {"n", <<>>, 132})
  end

  test "v5 selection accounts for the cost of probing the factored tree" do
    # The right leaf has 1,001 runs. Factoring lifts 1,000 and adds a
    # branch probe. At 1,993 dots only the expanded cost fits the budget.
    key = :binary.copy("k", 1_036_000)
    scope = {"n", key, "i"}
    common = :binary.copy(<<1, 1>>, 1000)
    tree = [1, 0, 0, uint(1000), common, 0, 0, uint(1001), common, 1, 1]
    cloud = for h <- 2003..3995, do: [0, uint(h)]
    bytes = token_packet(key, tree, cloud)

    assert {:ok, token} = Codec.decode(bytes, scope, :token, fn ^bytes, ^scope, :token -> :ok end)
    assert {:ok, ^bytes} = Codec.encode(token)
    assert D.contains?(token, {"n", <<>>, 3995})
    reject(token_packet(key, tree, tl(cloud)), :malformed, :token, scope)
  end

  test "invalid gaps, lengths, endpoints and work claims fail before authentication" do
    for pair <- [<<0, 1>>, <<1, 0>>, <<129, 0, 1>>, <<1, 129, 0>>, <<1>>] do
      reject(<<@token, 0, 0, 1, pair::binary>>, :malformed, :token)
    end

    maximum = :binary.copy(<<255>>, 127) <> <<127>>
    reject(<<@token, 0, maximum::binary, 1, 1, 1, 0>>, :limit, :token)
    reject(<<@token, 0, 0, 1, 1, maximum::binary, 0>>, :limit, :token)
    reject(<<@token, 0, 0, 128, 128, 1>>, :limit, :token)
    reject(@token <> :binary.copy(<<1>>, 513), :limit, :token)
    reject(<<@token, 2, 0, 1, 1, 1>>, :malformed, :token)
    reject(<<@token, 1, 0, 2, 0, 0, 2, 0, 0>>, :malformed, :token)
    reject(<<@token, 0, 0, 1, 1, 1, 1, 0, 2>>, :malformed, :token)
    many = :binary.copy(<<1, 1>>, 1024)
    reject(<<@token, 0, 0, 128, 8, many::binary, 128, 16>>, :limit, :token)
  end

  defp read(data, purpose \\ :record) do
    bytes = IO.iodata_to_binary(data)

    assert {:ok, decoded} =
             Codec.decode(bytes, @scope, purpose, fn ^bytes, @scope, ^purpose -> :ok end)

    decoded
  end

  defp reject(bytes, reason, purpose \\ :record, scope \\ @scope) do
    assert {:error, ^reason} =
             Codec.decode(bytes, scope, purpose, fn _, _, _ ->
               flunk("invalid packet reached verifier")
             end)
  end

  defp packet(version, tree, size) do
    binding = [0, 1, 0, 133, 1, uint(size), :binary.copy("v", size)]
    IO.iodata_to_binary([version, @header, tree, binding])
  end

  defp token_packet(key, tree, cloud) do
    header = [5, 2, 1, ?n, uint(byte_size(key)), key, 1, ?i]
    IO.iodata_to_binary([header, tree, uint(length(cloud)), cloud])
  end

  defp uint(n) when n < 128, do: n
  defp uint(n), do: [128 + rem(n, 128), uint(div(n, 128))]
end
