defmodule DITCSet.Ownership do
  @moduledoc false
  alias DITCSet.{Clock, Inputs, Lineage, Tree}
  alias DITCSet.Commit.Outcome

  # Pair generation and the leftmost full cell's binary heap index.
  # A repeated cell implies overlapping rights, whose generation strictly
  # increases even across joins. Disjoint successors have different cells.
  def number(generation, id) do
    cell = first_cell(id, 1) - 1
    sum = generation + cell
    div(sum * (sum + 1), 2) + cell
  end

  defp first_cell(1, index), do: index

  defp first_cell({:cell, _, index}, 1), do: index

  defp first_cell(id, index) when index >= 36_028_797_018_963_968,
    do: pack_path(id, <<index::56>>)

  defp first_cell({0, right}, index), do: first_cell(right, 2 * index + 1)
  defp first_cell({left, _}, index), do: first_cell(left, 2 * index)

  defp pack_path(1, bits), do: unpack(bits)
  defp pack_path({0, r}, bits), do: pack_path(r, <<bits::bitstring, 1::1>>)
  defp pack_path({l, _}, bits), do: pack_path(l, <<bits::bitstring, 0::1>>)

  defp unpack(bits) do
    n = bit_size(bits)
    <<index::size(^n)>> = bits
    index
  end

  # A group records provenance of a shared event value, never authority.
  # A changing owner leaves its group. Other owners retain their stamps.
  def retire(s, _, {:fork, _, _}, _, _), do: s
  def retire(%{shares: shares} = s, _, _, _, _) when map_size(shares) == 0, do: s

  def retire(s, [old], {kind, _, _}, %{revisions: [new]}, owners)
      when kind in [:receive, :transfer] do
    case Map.pop(s.shares, old) do
      {nil, _} ->
        s

      {{group, source}, shares} ->
        {_, before, _} = Map.fetch!(owners, old)
        {_, after_stamp, _} = Map.fetch!(s.owners, new)

        if before.tree === after_stamp.tree do
          ref = transfer_source(kind, source, before.id)
          %{s | shares: Map.put(shares, new, {group, ref})}
        else
          %{s | shares: shares}
        end
    end
  end

  def retire(s, inputs, _, _, _), do: %{s | shares: Map.drop(s.shares, inputs)}

  # Small paths already fit a machine word. A transfer of a wide cell
  # can refer to its unique producer instead of writing three integers.
  defp transfer_source(:transfer, {_, _} = ref, {:cell, d, _}) when d >= 56, do: {:pass, ref}
  defp transfer_source(_, _, _), do: nil

  def transfer(s, key, {:transfer, _, who} = cmd, %{revisions: [rev]} = o) do
    {s, stored} =
      case s.shares do
        %{^rev => {group, {:pass, source}}} ->
          {_, _, g} = Map.fetch!(s.owners, rev)
          {%{s | shares: %{s.shares | rev => {group, {key, 0}}}}, {:pass, g, source, who}}

        _ ->
          {s, {cmd, o}}
      end

    Inputs.save(s, s, key, {cmd, o}, stored) |> Lineage.rebind(s)
  end

  def fork(s, key, {:fork, rev, who} = cmd, %{revisions: [l, r]} = o) do
    {{group, source}, others} = Map.pop(s.shares, rev, {key, nil})
    {_, w, g} = Map.fetch!(s.owners, l)

    {left, right, stored} =
      case w.id do
        {:cell, d, x} ->
          # A deep single-cell fork has exactly two heap children.
          # A generation and one parent path determine all three revisions.
          parent = source || {d - 1, div(x, 2)}
          {{key, 0}, {key, 1}, {:split, g, parent, who}}

        _ ->
          {nil, nil, {cmd, o}}
      end

    shares = others |> Map.put(l, {group, left}) |> Map.put(r, {group, right})
    %{s | shares: shares} |> Inputs.save(s, key, {cmd, o}, stored) |> Lineage.rebind(s)
  end

  def project(%{shares: shares} = s) when map_size(shares) == 0, do: s

  def project(s) do
    groups =
      :maps.fold(
        fn rev, {group, ref}, acc ->
          {holder, %Clock{tree: tree, id: id}, g} = Map.fetch!(s.owners, rev)
          row = if ref, do: {holder, ref}, else: {holder, id, g}

          case acc do
            %{^group => {^tree, rows}} -> %{acc | group => {tree, [row | rows]}}
            %{} when not is_map_key(acc, group) -> Map.put(acc, group, {tree, [row]})
          end
        end,
        %{},
        s.shares
      )

    %{s | owners: Map.drop(s.owners, Map.keys(s.shares)), shares: {:groups, groups}}
  end

  def load(s) do
    {s, paths} = expand_splits(s)

    case s.shares do
      {:groups, groups} when is_map(groups) ->
        initial = %{s | shares: %{}}

        loaded = :maps.fold(&restore_group(&1, &2, &3, paths), initial, groups)
        DITCSet.Authority.validate(loaded, groups)

      shares when shares == %{} ->
        DITCSet.Authority.validate(s, %{})

      _ ->
        {:error, :indeterminate}
    end
  rescue
    _ in [
      KeyError,
      FunctionClauseError,
      MatchError,
      ArgumentError,
      CaseClauseError,
      BadMapError,
      ArithmeticError
    ] ->
      {:error, :indeterminate}
  catch
    :invalid -> {:error, :indeterminate}
  end

  defp restore_group(key, {tree, [_ | _] = rows}, acc, paths) do
    {{:fork, _, _}, %Outcome{}} = Map.fetch!(acc.requests, key)
    Enum.reduce(rows, acc, &restore_owner(&1, &2, key, tree, paths))
  end

  defp expand_splits(%{journal: nil} = s), do: {s, %{}}

  defp expand_splits(%{journal: {_, encoded}} = s) do
    {requests, paths} =
      :maps.fold(
        fn
          key, {kind, _, _, _}, acc when kind in [:split, :pass] ->
            split(key, acc, s.namespace, map_size(encoded))

          _, _, acc ->
            acc
        end,
        {s.requests, %{}},
        encoded
      )

    {%{s | requests: requests, journal: {requests, encoded}}, paths}
  end

  defp split(key, {_, paths} = acc, _, _) when is_map_key(paths, key), do: acc

  defp split({:ownership, _, _} = key, {rows, _} = acc, n, left) when left > 0 do
    {kind, g, source, holder} = Map.fetch!(rows, key)
    true = kind in [:split, :pass] and is_integer(g) and g > 0 and is_binary(holder)

    {{rows, paths}, d, x} = parent(source, acc, n, left, g)
    rev = revision(n, g - 1, d, x)

    if kind == :pass do
      true = match?({{:ownership, _, _}, _}, source)

      row =
        {{:transfer, rev, holder},
         %Outcome{effect: :ownership, revisions: [revision(n, g, d, x)]}}

      {%{rows | key => row}, Map.put(paths, key, {g, d, x, 0})}
    else
      l = revision(n, g, d + 1, 2 * x)
      r = revision(n, g, d + 1, 2 * x + 1)
      row = {{:fork, rev, holder}, %Outcome{effect: :ownership, revisions: [l, r]}}
      {%{rows | key => row}, Map.put(paths, key, {g, d + 1, 2 * x, 1})}
    end
  end

  defp split(_, _, _, _), do: throw(:invalid)

  defp parent({d, x}, acc, _, _, _) when is_integer(d) and is_integer(x) and x > 0 and d >= 16 do
    true = path?(d, x)
    {acc, d, x}
  end

  defp parent({key, b}, acc, n, left, g) when b in [0, 1] do
    {_, before} = next = split(key, acc, n, left - 1)
    {prior, depth, base, last} = Map.fetch!(before, key)
    true = b <= last
    true = g == prior + 1
    {next, depth, base + b}
  end

  defp parent(_, _, _, _, _), do: throw(:invalid)

  # The sentinel must sit exactly above the last path bit. Numbering
  # alone cannot distinguish a corrupted depth for the same heap index.
  defp path?(d, x) when is_integer(d) and d >= 0 and is_integer(x) and x > 0,
    do: byte_size(:binary.encode_unsigned(x)) * 8 > d and Bitwise.bsr(x, d) == 1

  defp path?(_, _), do: false

  defp revision(n, g, d, x), do: {n, number(g, {:cell, d, x})}

  defp restore_owner({holder, {key, side} = ref}, s, group, tree, paths) when side in [0, 1] do
    {g, d, base, last} = Map.fetch!(paths, key)
    true = side <= last
    add(s, holder, {:cell, d, base + side}, g, tree, group, ref)
  end

  defp restore_owner({holder, {:cell, d, x} = id, g}, s, group, tree, _) do
    true = path?(d, x)
    add(s, holder, id, g, tree, group, nil)
  end

  defp restore_owner({holder, id, g}, s, group, tree, _),
    do: add(s, holder, id, g, tree, group, nil)

  defp add(s, holder, id, g, tree, group, ref)
       when is_binary(holder) and is_integer(g) and g > 0 and id != 0 do
    true = Tree.identity(id) == id
    rev = {s.namespace, number(g, id)}
    if Map.has_key?(s.owners, rev), do: throw(:invalid)
    w = %Clock{namespace: s.namespace, id: id, tree: tree}

    %{
      s
      | shares: Map.put(s.shares, rev, {group, ref}),
        owners: Map.put(s.owners, rev, {holder, w, g})
    }
  end
end
