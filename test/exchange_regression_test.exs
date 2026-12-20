defmodule DITCSet.ExchangeRegressionTest do
  use ExUnit.Case, async: true
  alias DITCSet, as: D
  alias DITCSet.{Clock, Codec}

  @scope {"n", "k", "1"}

  # Test fixture only. No application should accept packets on this basis.
  defp roundtrip(object, purpose, label) do
    result = Codec.encode(object)
    assert match?({:ok, _}, result), "#{label} could not be encoded: #{inspect(result)}"
    {:ok, bytes} = result
    verifier = fn ^bytes, @scope, ^purpose -> :ok end
    assert {:ok, decoded} = Codec.decode(bytes, @scope, purpose, verifier)
    assert {:ok, ^bytes} = Codec.encode(decoded)
    assert decoded == object
    decoded
  end

  defp split(writer, 0), do: [writer]

  defp split(writer, levels) do
    {:ok, left, right} = Clock.fork(writer)
    split(left, levels - 1) ++ split(right, levels - 1)
  end

  defp inputs(mode, source, count \\ 128, size \\ 1, extra \\ 0) do
    value = :binary.copy("x", size)
    {:ok, root} = Clock.seed("n")
    {:ok, empty} = D.new("n", "k", "1")
    blind = D.blind(empty)

    {owner, coarse, missing} =
      Enum.reduce(1..count, {root, empty, []}, fn index, {writer, state, delayed} ->
        {writer, delayed} =
          case source do
            :non_write ->
              {:ok, next, _, _} = Clock.event(writer)
              {next, delayed}

            :delayed ->
              {:ok, next, _, packet} = D.put(writer, empty, blind, "z", mode)
              {next, [packet | delayed]}
          end

        payload = if index == 1, do: value <> :binary.copy("x", extra), else: value
        {:ok, next, state, _} = D.put(writer, state, blind, payload, mode)
        {next, state, delayed}
      end)

    owners = split(owner, 7)

    {fine, current} =
      Enum.reduce(Enum.take_every(owners, 2), {empty, nil}, fn w, {state, _} ->
        {:ok, next, state, _} = D.put(w, state, blind, value, mode)
        {state, next}
      end)

    {current, payload} =
      if count == 126 do
        {:ok, child, _} = Clock.fork(current)
        {child, value}
      else
        {current, "y"}
      end

    {:ok, _, _, future} = D.put(current, empty, blind, payload, mode)
    {coarse, fine, missing, future}
  end

  defp live(record), do: elem(D.get(record), 0)

  defp only_dot(record) do
    [dot] = Map.keys(live(record))
    dot
  end

  defp check(mode, source, target) do
    {a, b, missing, future} = inputs(mode, source)
    left = roundtrip(a, :record, "coarse input")
    right = roundtrip(b, :record, "fine input")

    if mode == :sparse do
      assert {:ok, packet} = Codec.encode(a)
      assert byte_size(packet) == 978
      assert {:ok, packet} = Codec.encode(b)
      assert byte_size(packet) == 1160
    end

    expected = Map.merge(live(a), live(b))
    assert map_size(expected) == 192

    for {first, second} <- [{left, right}, {right, left}] do
      assert {:ok, merged} = D.sync(first, second)
      assert live(merged) == expected
      assert {:ok, ^merged} = D.sync(second, first)
      assert {:ok, ^merged} = D.sync(merged, merged)
      check_output(mode, source, target, merged, missing, future)
    end
  end

  defp check_output(mode, source, target, merged, missing, future) do
    {expected, token} = D.get(merged)
    assert token == D.context(merged)
    {:ok, cleared, _} = D.clear(merged, token)

    {object, purpose, expected_live} =
      case target do
        :merged -> {merged, :record, expected}
        :token -> {token, :token, nil}
        :cleared -> {cleared, :record, %{}}
      end

    decoded = roundtrip(object, purpose, "#{mode} #{source} #{target}")

    if mode == :sparse do
      assert {:ok, <<3, _::binary>>} = Codec.encode(decoded)
    end

    if purpose == :record, do: assert(live(decoded) == expected_live)
    for dot <- Map.keys(expected), do: assert(D.contains?(decoded, dot))
    for packet <- missing, do: refute(D.contains?(decoded, only_dot(packet)))
    refute D.contains?(decoded, only_dot(future))

    removed = remove(target, decoded, merged)
    check_replay(removed, merged, missing, future)
  end

  defp remove(target, decoded, merged) do
    case target do
      :cleared ->
        decoded

      :token ->
        {:ok, state, _} = D.clear(merged, decoded)
        state

      :merged ->
        {:ok, state, _} = D.clear(decoded, D.context(decoded))
        state
    end
  end

  defp check_replay(removed, merged, missing, future) do
    assert {:ok, replayed} = D.sync(removed, merged)
    assert live(replayed) == %{}

    arrived =
      Enum.reduce([future | missing], replayed, fn packet, state ->
        {:ok, next} = D.sync(state, packet)
        next
      end)

    assert map_size(live(arrived)) == length(missing) + 1

    assert live(arrived) ==
             Map.new([future | missing], fn packet ->
               [binding] = Map.to_list(live(packet))
               binding
             end)

    decoded = roundtrip(arrived, :record, "filled gaps")
    assert {:ok, ^decoded} = D.sync(decoded, merged)
    roundtrip(D.context(decoded), :token, "filled context")

    for packet <- [future | missing] do
      {:ok, arrived} = D.sync(replayed, packet)
      assert live(arrived) == live(packet)
    end
  end

  for mode <- [:exact, :sparse],
      source <- [:non_write, :delayed],
      target <- [:merged, :token, :cleared] do
    test "#{mode} / #{source} / #{target}" do
      check(unquote(mode), unquote(source), unquote(target))
    end
  end

  @max_bytes 1_048_576

  # Digests come from the unmodified 20261216-155342 review checkout.
  test "previously encodable v2 and v3 records keep their exact bytes" do
    {left, right, future, _} = boundary(1)
    {:ok, merged} = D.sync(left, right)

    golden(merged, 2, 49_856, "047c37b07c22de525c47dcfc6c061b96edd3d2d0131ec82ba99eeeb12129a3ac")

    {:ok, larger} = D.sync(merged, future)
    golden(larger, 3, 2_124, "48d7b6db137c1e582ccde8b162420db6a2cafba346f04124cdd5ea416be52672")
  end

  test "the v2 packet exactly at the byte cap stays canonical" do
    {left, right, _, _} = boundary(5_256, 80)
    {:ok, merged} = D.sync(left, right)

    golden(
      merged,
      2,
      @max_bytes,
      "f62485bcf92ab765654cc8c6bc431caf5b77b597064d969efea533786c555f53"
    )
  end

  test "the 191-write v3 control still fits with 5,300-byte values" do
    {left, right, future, _} = boundary(5_300)
    {:ok, merged} = D.sync(left, right)
    {:ok, larger} = D.sync(merged, future)
    assert map_size(live(larger)) == 191

    golden(
      larger,
      3,
      1_014_424,
      "bece101d54da62c74aff2c7d06551953f9d49a973c9b4fe111b9051a3a15255e"
    )
  end

  test "a 190-write merge that fits only when factored crosses the wire in either order" do
    # The third case changes the exact-cap v2 fixture by one byte.
    for {size, extra, gap} <- [
          {5_300, 0, :non_write},
          {5_300, 0, :delayed},
          {5_256, 81, :non_write}
        ] do
      {left, right, future, delayed} = boundary(size, extra, gap)
      expected = Map.merge(live(left), live(right))
      assert map_size(expected) == 190
      {:ok, forward} = D.sync(left, right)
      {:ok, reverse} = D.sync(right, left)
      {packet, decoded} = checked(forward, :record)
      assert :binary.first(packet) == 4
      if size == 5300, do: assert(byte_size(packet) == 1_009_108)
      <<4, rest::binary>> = packet

      assert {:error, :malformed} =
               Codec.decode(<<3, rest::binary>>, @scope, :record, &unexpected/3)

      assert {:ok, ^packet} = Codec.encode(reverse)
      assert live(decoded) == expected
      token = roundtrip(D.context(decoded), :token, "byte boundary")
      for delta <- [future | delayed], do: refute(D.contains?(token, only_dot(delta)))
      {:ok, cleared, _} = D.clear(decoded, token)
      removed = roundtrip(cleared, :record, "removal")
      for dot <- Map.keys(expected), do: assert(D.contains?(removed, dot))
      {:ok, ^removed} = D.sync(removed, decoded)

      filled =
        Enum.reduce([future | delayed], removed, fn delta, acc ->
          {:ok, next} = D.sync(acc, delta)
          next
        end)

      assert live(filled) ==
               Map.new([future | delayed], &{only_dot(&1), Map.fetch!(live(&1), only_dot(&1))})

      assert {:ok, ^filled} = D.sync(filled, decoded)
      check_envelope(packet)
    end
  end

  test "a genuinely oversized record is rejected and its context remains exchangeable" do
    {left, right, _, _} = boundary(5_600)
    {:ok, merged} = D.sync(left, right)
    assert 190 * 5_600 > @max_bytes
    assert {:error, :limit} = Codec.encode(merged)
    {_, token} = checked(D.context(merged), :token)
    for dot <- Map.keys(live(merged)), do: assert(D.contains?(token, dot))

    oversized = :binary.copy(<<0>>, @max_bytes + 1)
    assert {:error, :limit} = Codec.decode(oversized, @scope, :record, &unexpected/3)
  end

  defp golden(record, version, size, digest) do
    {bytes, decoded} = checked(record, :record)
    assert :binary.first(bytes) == version
    assert byte_size(bytes) == size
    assert Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == digest
    assert live(decoded) == live(record)
  end

  defp checked(value, purpose) do
    assert {:ok, bytes} = Codec.encode(value)
    assert byte_size(bytes) <= @max_bytes
    # This verifier only accepts this fixture's local bytes, scope and purpose.
    verify = fn ^bytes, @scope, ^purpose -> :ok end
    assert {:ok, decoded} = Codec.decode(bytes, @scope, purpose, verify)
    assert {:ok, ^bytes} = Codec.encode(decoded)
    {bytes, decoded}
  end

  defp unexpected(_, _, _), do: flunk("unexpected verifier call")

  defp check_envelope(packet) do
    deny = fn ^packet, @scope, :record -> :deny end
    assert {:error, :untrusted} = Codec.decode(packet, @scope, :record, deny)
    assert {:error, :scope} = Codec.decode(packet, {"n", "other", "1"}, :record, &unexpected/3)
    assert {:error, :kind} = Codec.decode(packet, @scope, :token, &unexpected/3)
    truncated = binary_part(packet, 0, byte_size(packet) - 1)
    assert {:error, _} = Codec.decode(truncated, @scope, :record, &unexpected/3)
    assert {:error, _} = Codec.decode(packet <> <<0>>, @scope, :record, &unexpected/3)
  end

  defp boundary(size, extra \\ 0, gap \\ :non_write) do
    {a, b, delayed, future} = inputs(:sparse, gap, 126, size, extra)
    {coarse, left} = checked(a, :record)
    {fine, right} = checked(b, :record)

    if size == 5300 do
      assert byte_size(coarse) == 668_758
      assert byte_size(fine) == 340_360
    end

    {left, right, future, delayed}
  end
end
