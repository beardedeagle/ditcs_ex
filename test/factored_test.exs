defmodule FactoredTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec, Commit, History}

  @scope {"n", "k", "1"}
  @v2 <<2, 2, 1, ?n, 1, ?k, 1, ?1>>
  @v3 <<3, 2, 1, ?n, 1, ?k, 1, ?1>>
  defp read(bytes), do: Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :ok end)

  test "old v2 leaves with unequal endpoint extensions round-trip byte for byte" do
    bytes = <<@v2, 1, 0, 3, 1, 5, 9, 0, 4, 1, 6, 10, 0>>
    assert {:ok, token} = read(bytes)
    assert {:ok, ^bytes} = Codec.encode(token)

    assert {{3, [{6, 9}]}, {0, [{5, 5}]}, {0, {4, 10}}} ==
             token.history.region

    for h <- 1..11 do
      assert D.contains?(token, {"n", <<>>, h}) == (h in 1..3 or h in 5..9)
      assert D.contains?(token, {"n", <<1::1>>, h}) == (h in 1..4 or h in 6..10)
    end
  end

  test "v3 is authenticated, canonical, bounded and never expanded into v2 on decode" do
    # 32 shared runs in each of 512 leaves exceed the v2 entry budget.
    pairs = for h <- 2..64//2, into: <<>>, do: <<h, h>>
    branch = <<1, 0, 0, 1, 65, 65, 0, 0, 0>>
    subtree = Enum.reduce(1..7, branch, fn _, t -> <<1, t::binary, t::binary>> end)
    prefix = <<@v3, 2, 0, 32, pairs::binary>>
    bytes = prefix <> subtree <> subtree <> <<0>>
    assert {:ok, token} = read(bytes)
    assert {:ok, ^bytes} = Codec.encode(token)

    assert {:error, :untrusted} =
             Codec.decode(bytes, @scope, :token, fn ^bytes, @scope, :token -> :deny end)

    assert {:error, :kind} = Codec.decode(bytes, @scope, :record, fn _, _, _ -> :ok end)
    assert {:error, :version} = read(<<6, 2>>)
    assert {:error, :malformed} = read(<<5, 2>>)
    assert {:error, :malformed} = read(<<4, 2>>)
    assert {:error, :malformed} = read(<<4, binary_part(bytes, 1, byte_size(bytes) - 1)::binary>>)
    assert {:error, :malformed} = read(bytes <> <<0>>)

    for n <- [0, 1, 8, 9, 10, 11, 60, byte_size(bytes) - 1],
        do: assert({:error, _} = read(binary_part(bytes, 0, n)))

    # Empty, overlapping, redundant or unfactored children and an avoidable v3.
    for body <- [
          <<2, 0, 0>>,
          <<2, 0, 1, 3, 2>>,
          <<2, 0, 1, 129, 0, 4>>,
          <<2, 1, 0, 0, 0, 0, 0, 0, 0, 0>>,
          <<2, 2, 0, 0, 1, 0, 0, 0, 0, 0>>,
          <<1, 0, 1, 0, 0, 2, 0, 0>>,
          <<2, 1, 0, 0, 0, 1, 2, 2, 0, 0, 0, 0>>
        ] do
      assert {:error, :malformed} = read(@v3 <> body)
      assert {:error, :malformed} = read(<<4, 2, 1, ?n, 1, ?k, 1, ?1>> <> body)
    end

    for invalid <- [<<0, 0, 1, 64, 65>>, <<0, 0, 1, 66, 66, 0, 0, 1, 66, 67>>] do
      assert {:error, :malformed} = read(prefix <> invalid <> subtree <> <<0>>)
    end

    overlap = :binary.replace(subtree, <<0, 0, 1, 65, 65>>, <<0, 0, 1, 64, 65>>)
    assert {:error, :malformed} = read(prefix <> overlap <> subtree <> <<0>>)
    assert {:error, :malformed} = read(prefix <> subtree <> subtree <> <<1, 0, 2>>)
    assert {:error, :limit} = read(@v3 <> <<2, 0, 128, 128, 1>>)
    assert {:error, :limit} = read(@v3 <> :binary.copy(<<1>>, 513))
    assert {:error, :limit} = read(prefix <> subtree <> subtree <> <<129, 128, 1>>)
  end

  test "v3 bounds ancestor validation and probe work even within the entry and depth caps" do
    # A spine with 512 distinct ancestor runs, an empty right sibling at
    # every level and a single long leaf. All endpoints are below 16,384.
    uint = fn
      n when n < 128 -> <<n>>
      n -> <<128 + rem(n, 128), div(n, 128)>>
    end

    spine =
      for i <- 1..512, into: <<>> do
        h = uint.(2 * i)
        <<2, 0, 1>> <> h <> h
      end

    tail = fn count ->
      pairs =
        for i <- 1..count, into: <<>> do
          h = uint.(1024 + 2 * i)
          h <> h
        end

      <<0, 0>> <> uint.(count) <> pairs <> :binary.copy(<<0, 0, 0>>, 512)
    end

    packet = fn count -> @v3 <> spine <> tail.(count) end
    valid = packet.(1000) <> <<0>>
    assert {:ok, token} = read(valid)
    assert {:ok, ^valid} = Codec.encode(token)

    # Refuse the declared probes before trying to read the absent cloud.
    assert {:error, :limit} = read(packet.(1000) <> uint.(2048))
    assert {:error, :limit} = read(packet.(2000) <> <<0>>)

    # Adjacent inherited heights form one v2 prefix at every leaf. The
    # larger v4 claim fits the entry cap and ancestor checks alone, but
    # cannot pay for the additional byte projection within the same budget.
    adjacent =
      for i <- 2..512, into: <<2, 1, 0>> do
        h = uint.(i)
        <<2, 0, 1>> <> h <> h
      end

    fallback = fn count -> <<4, 2, 1, ?n, 1, ?k, 1, ?1>> <> adjacent <> tail.(count) <> <<0>> end

    assert {:error, :malformed} = read(fallback.(1160))
    assert {:error, :limit} = read(fallback.(1180))
  end

  test "overlapping evidence and bridging runs normalize across different groupings" do
    :rand.seed(:exsss, {778, 110, 96})

    for _ <- 1..100 do
      xs =
        for _ <- 1..18 do
          depth = :rand.uniform(5) - 1
          path = <<:rand.uniform(16)::size(depth)>>
          lo = :rand.uniform(18)
          {path, lo, lo + :rand.uniform(6)}
        end

      parts = Enum.map(xs, &History.singleton(nil, [&1], :sparse))
      result = Enum.reduce(parts, &History.union/2)
      assert result == Enum.reduce(Enum.shuffle(parts), &History.union/2)

      for i <- 0..15, h <- 1..25 do
        point = <<i::4>>

        expected =
          Enum.any?(xs, fn {path, lo, hi} ->
            n = bit_size(path)
            match?(<<^path::bitstring-size(^n), _::bitstring>>, point) and h in lo..hi
          end)

        assert History.contains?(result, {"n", point, h}) == expected
      end

      token = %D.Token{scope: @scope, history: result}
      assert {:ok, bytes} = Codec.encode(token)
      assert {:ok, ^token} = read(bytes)
    end
  end

  test "unequal depths, rejoined owners, mixed writes and stale resolution" do
    {:ok, s} = D.new("n", "k", "1")
    {:ok, root} = Clock.seed("n")
    {:ok, w, coarse, _} = D.put(root, s, D.blind(s), "old", :sparse)
    {:ok, a, b} = Clock.fork(w)
    {:ok, b, c} = Clock.fork(b)
    {:ok, a, _, x} = D.put(a, s, D.blind(s), "left", :sparse)
    {:ok, b, _, y} = D.put(b, s, D.blind(s), "middle", :exact)
    {:ok, ac} = Clock.join(a, c)
    {:ok, ac, _, z} = D.put(ac, s, D.blind(s), "right", :sparse)
    {:ok, full} = Clock.join(b, ac)
    {:ok, bytes} = Codec.encode(D.context(coarse))
    {:ok, old} = read(bytes)

    all =
      Enum.reduce([x, y, z], coarse, fn d, acc ->
        {:ok, r} = D.sync(acc, d)
        r
      end)

    {:ok, _, final, _} = D.put(full, all, old, "new", :sparse)
    assert Enum.sort(Map.values(final.live)) == ~w(left middle new right)
    for dot <- Map.keys(final.live), do: refute(D.contains?(old, dot))
    assert {:ok, packet} = Codec.encode(final)

    assert {:ok, ^final} =
             Codec.decode(packet, @scope, :record, fn ^packet, @scope, :record -> :ok end)
  end

  test "an adapter can preflight exchange before accepting a private decision" do
    {:ok, s, root} = Commit.new("n", "a")
    {:ok, empty} = Commit.read(s, @scope)

    {:ok, p} =
      Commit.propose(
        s,
        "a",
        "large",
        {:put, root, D.blind(empty), :binary.copy("x", 1_048_576), :exact}
      )

    assert {:error, :limit} = preflight(s, p)
    assert {:ok, _} = Commit.peek(s, root)
    {:ok, q} = Commit.propose(s, "a", "small", {:put, root, D.blind(empty), "y", :exact})
    assert {:ok, _, _} = preflight(s, q)
  end

  test "whole-packet fallback counts a prefix, both adjacent endpoints, a cloud and long scope" do
    # Unequal leaves join the common interval 126..128 at opposite ends.
    # The small packet defines the expanded size independently of v4.
    left = History.singleton(nil, [{<<0::1>>, 1, 128}], :sparse)
    right = History.singleton(nil, [{<<1::1>>, 126, 130}], :sparse)

    high =
      History.union(
        History.singleton(nil, [{<<>>, 16_384, 16_384}], :sparse),
        History.singleton(nil, [{<<>>, 32_768, 32_768}], :sparse)
      )

    h = left |> History.union(right) |> History.union(high)
    cloud = MapSet.new([{"n", <<>>, 129}])
    token = %D.Token{scope: @scope, history: %{h | cloud: cloud}}
    {:ok, <<2, _::binary>> = packet} = Codec.encode(token)
    # A one-byte key and its one-byte size are replaced by a three-byte
    # size and a long key. Factoring the two high runs saves enough bytes.
    for extra <- [0, 1] do
      key = :binary.copy("k", 1_048_576 - byte_size(packet) - 1 + extra)
      scope = {"n", key, "1"}
      original = %{token | scope: scope}
      assert {:ok, bytes} = Codec.encode(original)
      assert :binary.first(bytes) == if(extra == 0, do: 2, else: 4)
      if extra == 0, do: assert(byte_size(bytes) == 1_048_576)

      assert {:ok, ^original} =
               Codec.decode(bytes, scope, :token, fn ^bytes, ^scope, :token -> :ok end)

      if extra == 1 do
        <<4, 2, 1, ?n, a, b, c, _::binary>> = bytes
        rest = binary_part(bytes, 7 + byte_size(key), byte_size(bytes) - 7 - byte_size(key))
        # Take one byte out of the key. The same factored body is no longer necessary.
        smaller = binary_part(key, 0, byte_size(key) - 1)
        assert a > 128
        wrong = <<4, 2, 1, ?n, a - 1, b, c, smaller::binary, rest::binary>>

        assert {:error, :malformed} =
                 Codec.decode(wrong, {"n", smaller, "1"}, :token, fn _, _, _ ->
                   flunk("unnecessary fallback")
                 end)
      end
    end
  end

  defp preflight(s, p) do
    with {:ok, next, receipt} <- Commit.decide(s, p),
         {:ok, r} <- Commit.read(next, @scope),
         {:ok, _} <- Codec.encode(r),
         {:ok, _} <- Codec.encode(D.context(r)),
         {:ok, _} <- Codec.encode(receipt.effect),
         do: {:ok, next, receipt}
  end
end

defmodule LegacyBudgetTest do
  use ExUnit.Case, async: true
  alias DITCSet.Codec

  test "valid v2 with many adjacent inherited prefixes still reencodes" do
    # A spine with a large run list at one leaf. The old format stores
    # each entry once and has no dot probes in this packet.
    uint = fn
      n when n < 128 -> <<n>>
      n -> <<128 + rem(n, 128), div(n, 128)>>
    end

    pairs =
      for i <- 1..4000, into: <<>> do
        b = uint.(128 + i * 2)
        b <> b
      end

    tail = <<0, 128, 1>> <> uint.(4000) <> pairs
    spine = Enum.reduce(128..1//-1, tail, fn i, acc -> <<1, 0>> <> uint.(i) <> <<0>> <> acc end)
    bytes = <<2, 2, 1, ?n, 1, ?k, 1, ?1>> <> spine <> <<0>>
    {:ok, token} = Codec.decode(bytes, {"n", "k", "1"}, :token, fn _, _, _ -> :ok end)
    assert {:ok, ^bytes} = Codec.encode(token)
  end
end
