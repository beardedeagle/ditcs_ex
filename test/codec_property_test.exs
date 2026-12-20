defmodule CodecPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias DITCSet.{Clock, Codec}

  property "arbitrary binary fields survive both profiles and an observed removal" do
    check all(
            namespace <- binary(),
            key <- binary(),
            incarnation <- binary(),
            payload <- binary()
          ) do
      scope = {namespace, key, incarnation}
      {:ok, w} = Clock.seed(namespace)
      {:ok, s} = DITCSet.new(namespace, key, incarnation)

      for mode <- [:exact, :sparse] do
        {:ok, _, record, delta} = DITCSet.put(w, s, DITCSet.blind(s), payload, mode)
        token = roundtrip(DITCSet.context(record), scope, :token)
        {:ok, cleared, _} = DITCSet.clear(s, token)
        replay = roundtrip(delta, scope, :delta)
        assert {:ok, ^cleared} = DITCSet.sync(roundtrip(cleared, scope, :record), replay)
        assert DITCSet.get(cleared) == {%{}, token}
        assert elem(DITCSet.get(replay), 0) == %{{namespace, <<>>, 1} => payload}
      end
    end
  end

  defp roundtrip(data, scope, purpose) do
    assert DITCSet.scope(data) == scope
    {:ok, bytes} = Codec.encode(data)
    {:ok, decoded} = Codec.decode(bytes, scope, purpose, fn ^bytes, ^scope, ^purpose -> :ok end)
    assert data == decoded
    decoded
  end
end
