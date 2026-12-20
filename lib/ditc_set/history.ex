defmodule DITCSet.History do
  @moduledoc false
  alias DITCSet.{Clock, Positions, Region}

  @empty {0, []}
  defstruct positions: %{}, cloud: MapSet.new(), region: @empty

  @type t :: %__MODULE__{
          positions: Positions.t(),
          cloud: MapSet.t(Clock.dot()),
          region: Region.t()
        }

  # A history always belongs to a verified scope. Avoid embedding a
  # large namespace in every cloud entry. Live bindings remain qualified.
  @compile {:inline, key: 1}
  def key({n, x, h}) when byte_size(n) > 64, do: {<<>>, x, h}
  def key(dot), do: dot

  def dots(cloud, {n, _, _}) when byte_size(n) > 64,
    do: Enum.map(cloud, fn {_, x, h} -> {n, x, h} end)

  def dots(cloud, _), do: MapSet.to_list(cloud)

  def contains?(history, dot, probe \\ :any)

  def contains?(%{region: @empty, cloud: cloud}, dot, _), do: MapSet.member?(cloud, key(dot))

  def contains?(history, {_, x, h} = dot, probe),
    do: MapSet.member?(history.cloud, key(dot)) or Region.contains?(history.region, x, h, probe)

  def singleton(dot, _, :exact),
    do: %__MODULE__{cloud: MapSet.new([key(dot)]), positions: Positions.put(%{}, dot)}

  def singleton(_, ranges, :sparse) do
    region = Enum.reduce(ranges, @empty, fn {path, a, b}, t -> Region.insert(t, path, a, b) end)
    %__MODULE__{region: region}
  end

  # Only fresh, fenced issuance has this property. Its actual footprint
  # cannot contain any earlier witness, even one in the explicit cloud.
  def issue(h, dot, _, :exact), do: {add_dot(h, dot), nil}

  def issue(h, _, {:footprint, region}, :sparse),
    do: {%{h | region: Region.extend(h.region, region)}, region}

  def issue(h, _, [{path, height, height}], :sparse) do
    region = Region.insert(@empty, path, height, height)
    {%{h | region: Region.add_fresh(h.region, region, height)}, region}
  end

  def issue(h, dot, ranges, :sparse) do
    region = singleton(dot, ranges, :sparse).region
    {%{h | region: Region.union(h.region, region)}, region}
  end

  def add_dot(h, dot),
    do: %{h | cloud: MapSet.put(h.cloud, key(dot)), positions: Positions.put(h.positions, dot)}

  def drop_dot(h, dot),
    do: %{
      h
      | cloud: MapSet.delete(h.cloud, key(dot)),
        positions: Positions.delete(h.positions, dot)
    }

  def with_cloud(h, cloud), do: %{h | cloud: cloud, positions: Positions.new(cloud)}

  # Equal regions or equal clouds already exclude every cross-hit.
  def union(a, b), do: union(a, b, nil)
  def union(%{region: r} = a, %{region: r} = b, _), do: join_clouds(a, b, r)

  def union(%{cloud: cloud} = a, %{cloud: cloud} = b, _),
    do: %{a | region: Region.union(a.region, b.region)}

  def union(a, b, ns) do
    left = prune(a, b, ns)
    right = prune(b, a, ns)
    join_clouds(left, right, Region.union(a.region, b.region))
  end

  defp join_clouds(a, b, r) do
    %__MODULE__{
      cloud: MapSet.union(a.cloud, b.cloud),
      positions: Positions.union(a.positions, b.positions),
      region: r
    }
  end

  defp prune(h, %{region: @empty}, _), do: h

  defp prune(%{cloud: cloud} = h, peer, ns) do
    case MapSet.size(cloud) do
      0 -> h
      n when n > 8 and is_binary(ns) -> prune_many(h, peer, n, ns)
      _ -> prune_list(h, peer)
    end
  end

  defp prune_many(h, peer, n, ns) do
    case Region.single_height(peer.region) do
      nil ->
        case Positions.bounded(h.positions, ns, peer.region, div(n, 4)) do
          :broad -> prune_list(h, peer)
          candidates -> remove_covered(h, peer.region, candidates)
        end

      height ->
        candidates = Positions.candidates(h.positions, ns, height, peer.region)

        if length(candidates) < n,
          do: remove_covered(h, peer.region, candidates),
          else: prune_list(h, peer)
    end
  end

  defp remove_covered(h, region, candidates) do
    Enum.reduce(candidates, h, fn {_, x, height} = dot, acc ->
      if MapSet.member?(acc.cloud, key(dot)) and Region.contains?(region, x, height, :any),
        do: drop_dot(acc, dot),
        else: acc
    end)
  end

  defp prune_list(h, peer) do
    common = if 2 * MapSet.size(peer.cloud) > MapSet.size(h.cloud), do: peer.cloud
    dots = MapSet.to_list(h.cloud)

    case covered(dots, peer.region, common, MapSet.size(h.cloud)) do
      [] ->
        h

      hits ->
        cloud = MapSet.difference(h.cloud, MapSet.new(hits))
        positions = Enum.reduce(hits, h.positions, &Positions.delete(&2, &1))
        %{h | cloud: cloud, positions: positions}
    end
  end

  defp covered(dots, {base, _} = leaf, peer, _) when is_integer(base),
    do: leaf_hits(dots, leaf, peer, [])

  defp covered(dots, region, peer, n) do
    if n <= 8 or Region.shallow?(region) do
      direct_hits(dots, region, peer)
    else
      Enum.reduce(batch(dots, region), [], &add_hit(&1, peer, &2))
    end
  end

  defp direct_hits(dots, region, peer) do
    Enum.reduce(dots, [], fn {_, x, h} = d, xs ->
      add_hit({d, Region.contains?(region, x, h)}, peer, xs)
    end)
  end

  defp add_hit({d, true}, peer, xs) do
    if is_nil(peer) or not MapSet.member?(peer, d), do: [d | xs], else: xs
  end

  defp add_hit(_, _, xs), do: xs

  defp leaf_hits([], _, _, acc), do: acc

  defp leaf_hits([{_, _, h} = dot | tail], leaf, peer, acc) do
    acc =
      if (is_nil(peer) or not MapSet.member?(peer, dot)) and Region.member?(leaf, h),
        do: [dot | acc],
        else: acc

    leaf_hits(tail, leaf, peer, acc)
  end

  # Resolve each distinct point once per batch, including implicit zeros.
  def batch(dots, region) do
    {hits, _} =
      Enum.map_reduce(dots, {%{}, region}, fn {_, x, h} = d, {paths, tree} = acc ->
        case paths do
          %{^x => index} ->
            {{d, Region.on_path?(index, h)}, acc}

          _ ->
            {index, tree} = Region.path(tree, x)
            {{d, Region.on_path?(index, h)}, {Map.put(paths, x, index), tree}}
        end
      end)

    hits
  end
end
