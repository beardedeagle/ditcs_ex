defmodule ReadmeTest do
  use ExUnit.Case, async: true

  test "all public walkthroughs run independently" do
    markdown = File.read!(Path.expand("../README.md", __DIR__))
    blocks = Regex.scan(~r/^```elixir\n(.+?)^```/ms, markdown, capture: :all_but_first)
    assert length(blocks) == 3

    for [example] <- blocks,
        do: assert({:ok, _} = Code.eval_string(example, [], file: "README.md"))
  end
end
