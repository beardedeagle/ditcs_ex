defmodule ClockTest do
  use ExUnit.Case, async: true
  alias DITCSet.{Clock, Tree}

  defp root do
    {:ok, w} = Clock.seed("n")
    w
  end

  defp advance(w, n) do
    Enum.reduce(1..n//1, w, fn _, s ->
      {:ok, next, _, _} = Clock.event(s)
      next
    end)
  end

  test "right owner receives before diff, anonymous data cannot issue or transfer" do
    {:ok, a, b} = Clock.fork(root())
    {:ok, a, d, _} = Clock.event(a)
    peek = Clock.peek(a)
    assert {:error, _} = Clock.event(peek)
    assert {:error, _} = Clock.join(peek, b)
    assert {:error, _} = Clock.observe(b, a)
    assert {:ok, next, {"n", <<1::1>>, 1}, [{<<1::1>>, 1, 1}]} = Clock.event(b, peek)
    assert Clock.seen?(next, d)
    refute Clock.owns?(next, <<>>)
    assert Clock.leq?(peek, next)
    refute Clock.leq?(next, peek)
    assert {:error, :overlap} = Clock.join(a, a)
    {:ok, other} = Clock.seed("m")
    assert {:error, :namespace} = Clock.join(a, other)
    assert {:error, :namespace} = Clock.observe(a, Clock.peek(other))
    refute Clock.seen?(other, d)
  end

  test "disconnected fill has one witness" do
    {:ok, l, r} = Clock.fork(root())
    {:ok, a, b} = Clock.fork(l)
    {:ok, c, d} = Clock.fork(r)
    {:ok, l} = Clock.join(advance(a, 2), b)
    {:ok, r} = Clock.join(advance(c, 2), d)
    {:ok, w} = Clock.join(l, r)

    assert {:ok, after_fill, {"n", <<1::2>>, 2}, [{<<1::2>>, 1, 2}, {<<3::2>>, 1, 2}]} =
             Clock.event(w)

    assert after_fill.tree == 2
  end

  test "different before-images give the same result but different ranges" do
    {:ok, l, r} = Clock.fork(root())

    for i <- 0..1 do
      {:ok, w} = Clock.join(advance(l, 2), advance(r, i))
      assert {:ok, next, {"n", <<1::1>>, 2}, [{<<1::1>>, lo, 2}]} = Clock.event(w)
      assert next.tree == 2 and lo == i + 1
    end
  end

  test "normalization preserves evaluation, grow breaks ties right and prioritizes expansions" do
    assert Tree.normalize({0, {1, 1, 1}, 1}) == {1, 1, 0}
    assert Tree.identity({{1, 1}, {1, 1}}) == 1
    assert Tree.split(0) == {0, 0}
    assert Tree.step({{1, 0}, {0, 1}}, 0) == {0, 0, {0, 0, 1}}
    {id, tree} = Enum.reduce(1..130, {1, 1}, fn _, {id, t} -> {{id, 0}, {0, t, 0}} end)
    # Every sibling is unowned. A constant branch on the right costs an expansion.
    expected = Enum.reduce(1..130, 2, fn _, t -> {0, t, 0} end)
    assert Tree.step({id, {0, 1}}, {0, tree, 0}) == {0, expected, 0}
  end

  test "deep subdivision preserves every child, paths and left endpoints differ" do
    {w, others} =
      Enum.reduce(1..100, {root(), []}, fn _, {w, acc} ->
        {:ok, a, b} = Clock.fork(w)
        {b, [a | acc]}
      end)

    path = <<-1::100>>
    assert {:ok, next, {"n", ^path, 1}, [{^path, 1, 1}]} = Clock.event(w)
    refute Clock.owns?(next, <<-1::99>>)
    assert Clock.owns?(next, path)

    all =
      Enum.reduce(others, next, fn c, w ->
        {:ok, w} = Clock.join(w, c)
        w
      end)

    assert all.id == 1
    assert Clock.height(all, path) == 1
    {:ok, a, _} = Clock.fork(root())
    {:ok, b, _} = Clock.fork(a)
    {:ok, c, _} = Clock.fork(b)

    for {owner, depth} <- Enum.with_index([a, b, c], 1) do
      assert {:ok, _, {"n", <<>>, 1}, [{cell, 1, 1}]} = Clock.event(owner)
      assert bit_size(cell) == depth
    end
  end

  test "illegal rollback can repeat a dot and overlap the whole footprint" do
    saved = root()
    {:ok, _, d, f} = Clock.event(saved)
    assert {:ok, _, ^d, ^f} = Clock.event(saved)
  end
end
