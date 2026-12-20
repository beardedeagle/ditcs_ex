defmodule CodecTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec}

  @scope {"n", "k", "i"}
  @header <<1, 1, 1, ?n, 1, ?k, 1, ?i>>
  @token <<1, 2, 1, ?n, 1, ?k, 1, ?i>>
  @zero <<0, 1>>
  @quarter <<2, 64, 2>>
  @half <<1, 128, 1>>

  defp read(bytes, purpose \\ :record),
    do: Codec.decode(bytes, @scope, purpose, fn _, _, _ -> :ok end)

  test "handwritten v1 records, tokens, deltas and empty-but-accounted state" do
    {:ok, s} = D.new("n", "k", "i")
    {:ok, w} = Clock.seed("n")
    {:ok, _, one, delta} = D.put(w, s, D.blind(s), "8")
    packet = <<@header, 1, @zero, 1, @zero, 1, ?8>>
    assert {:ok, ^packet} = Codec.encode(one)
    assert {:ok, ^delta} = read(packet, :delta)
    assert {:ok, <<@token, 1, @zero>>} = Codec.encode(D.context(one))
    assert {:ok, _, clear} = D.clear(s, D.context(one))
    assert {:ok, <<@header, 1, @zero, 0>>} = Codec.encode(clear)
    assert {:ok, ^clear} = read(<<@header, 1, @zero, 0>>)
    assert {:error, _} = Codec.encode(w)
    assert {:error, _} = Codec.encode(Clock.peek(w))
  end

  test "numerical order despite different bit lengths and map insertion order" do
    packet =
      <<@header, 4, @zero, 0, 128, 1, @quarter, @half, 3, @zero, 1, ?a, @quarter, 1, ?b, @half, 1,
        ?c>>

    assert {:ok, s} = read(packet)
    live = Map.new([{{"n", <<1::1>>, 1}, "c"}, {{"n", <<1::2>>, 2}, "b"}, {{"n", <<>>, 1}, "a"}])
    assert {^live, _} = D.get(s)
    assert {:ok, ^packet} = Codec.encode(%{s | live: live})
    assert D.contains?(s, {"n", <<>>, 128})
    bytes = :binary.copy("a", 130)
    long = <<1, 1, 130, 1, bytes::binary, 0, 0, 1, @zero, 1, @zero, 130, 1, bytes::binary>>
    assert {:ok, record} = Codec.decode(long, {bytes, "", ""}, :record, fn _, _, _ -> :ok end)
    assert {:ok, ^long} = Codec.encode(record)
  end

  test "purpose, namespace and provenance are independently checked" do
    bytes = <<@header, 0, 0>>

    assert {:error, :untrusted} =
             Codec.decode(bytes, @scope, :record, fn ^bytes, @scope, :record -> :deny end)

    assert {:error, :scope} = Codec.decode(bytes, {"n", "k", "j"}, :record, fn _, _, _ -> :ok end)
    assert {:error, :kind} = read(bytes, :token)
    assert {:error, _} = read(<<@token, 0>>, :record)
    assert {:error, _} = read(bytes, :writer)
    assert {:error, _} = Codec.decode(bytes, @scope, :record, nil)
  end

  test "noncanonical, truncated, unsorted, duplicated, uncovered and oversized inputs fail closed" do
    valid = <<@header, 1, @zero, 1, @zero, 1, ?8>>
    for n <- 0..(byte_size(valid) - 1), do: assert({:error, _} = read(binary_part(valid, 0, n)))

    bad = [
      <<3, 1, 0, 0, 0, 0, 0>>,
      <<1, 3, 0, 0, 0, 0>>,
      <<valid::binary, 0>>,
      <<@header, 128, 0, 0>>,
      <<@header, 1, 0, 0, 0>>,
      <<@header, 1, 2, 65, 1, 0>>,
      <<@header, 1, 2, 128, 1, 0>>,
      <<@header, 2, @zero, @zero, 0>>,
      <<@header, 2, @half, @quarter, 0>>,
      <<@header, 2, @zero, @half, 2, @half, 0, @zero, 0>>,
      <<@header, 1, @zero, 2, @zero, 0, @zero, 0>>,
      <<@header, 1, @zero, 1, @half, 0>>,
      <<@header, 1, 129, 4>>,
      <<@header, 129, 128, 1>>,
      <<@header, 1, 0>> <> :binary.copy(<<128>>, 129) <> <<1, 0>>,
      <<1, 1, 255, 255, 255, 127>>,
      :binary.copy(<<0>>, 1_048_577)
    ]

    for bytes <- bad, do: assert({:error, _} = read(bytes))
    assert {:error, :limit} = read(<<@header, 1, 129, 4>>)
    assert {:error, :limit} = read(<<@header, 129, 128, 1>>)
    assert {:error, :limit} = read(List.last(bad))
  end

  test "separate compact format keeps bare dots and runs without invented writes" do
    {:ok, w} = Clock.seed("n")
    {:ok, s} = D.new("n", "k", "i")
    {:ok, w, s, _} = D.put(w, s, D.blind(s), "x")
    {:ok, w, _, _} = Clock.event(w)
    {:ok, _, s, _} = D.put(w, s, D.blind(s), "y", :sparse)

    for {object, purpose} <- [{s, :record}, {D.context(s), :token}] do
      assert {:ok, <<2, _::binary>> = bytes} = Codec.encode(object)
      assert {:ok, ^object} = read(bytes, purpose)
      refute D.contains?(object, {"n", <<>>, 2})
    end

    prefix = <<2, 2, 1, ?n, 1, ?k, 1, ?i>>

    for body <- [
          <<0, 0, 0, 0>>,
          <<0, 1, 0, 1, @zero>>,
          <<0, 1, 1, 2, 4, 0>>,
          <<0, 0, 1, 4, 3, 0>>,
          <<0, 0, 2, 3, 4, 5, 6, 0>>,
          <<1, 0, 1, 0, 0, 1, 0, 0>>,
          <<3, 0>>,
          :binary.copy(<<1>>, 513)
        ] do
      assert {:error, _} = read(prefix <> body, :token)
    end
  end

  test "multi-octet point length, maximum integer and compact work budget" do
    height = :binary.copy(<<255>>, 127) <> <<127>>
    packet = <<@token, 1, 129, 1, 0::128, 128, height::binary>>
    assert {:ok, token} = read(packet, :token)
    assert D.contains?(token, {"n", <<1::129>>, Integer.pow(2, 896) - 1})
    assert {:ok, ^packet} = Codec.encode(token)

    assert {:error, :limit} =
             read(<<@token, 1, 0>> <> :binary.copy(<<255>>, 128) <> <<1>>, :token)

    # A bounded tree with individually valid counts can still require too many probes.
    tree = :binary.copy(<<1>>, 128) <> <<0, 1, 0>> <> :binary.copy(<<0, 0, 0>>, 128)
    prefix = <<2, 2, 1, ?n, 1, ?k, 1, ?i>>
    assert {:error, :limit} = read(prefix <> tree <> <<128, 128, 1>>, :token)
    assert {:error, :limit} = read(prefix <> <<0, 0, 128, 128, 1>>, :token)
    assert {:ok, s} = D.new("n", "k", "i")
    assert {:ok, w} = Clock.seed("n")
    {:ok, _, oversized, _} = D.put(w, s, D.blind(s), :binary.copy("x", 1_048_576))
    assert {:error, :limit} = Codec.encode(oversized)
  end

  test "seeded malformed bytes never raise and accepted packets reencode identically" do
    :rand.seed(:exsss, {321, 788, 12})

    for _ <- 1..2000 do
      data = for _ <- 1..:rand.uniform(80), into: <<>>, do: <<:rand.uniform(256) - 1>>

      for bytes <- [data, @header <> data, <<2, 1, 1, ?n, 1, ?k, 1, ?i>> <> data] do
        case read(bytes) do
          {:ok, s} -> assert {:ok, ^bytes} = Codec.encode(s)
          {:error, reason} -> assert is_atom(reason)
        end
      end
    end
  end
end
