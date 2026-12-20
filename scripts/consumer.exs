false = Code.ensure_loaded?(Oracle)
false = Code.ensure_loaded?(FaultAdapter)
false = Enum.any?(Application.started_applications(), fn {name, _, _} -> name == :ditcset end)
markdown = File.read!(Path.join(System.fetch_env!("DITCSET_PATH"), "README.md"))
examples = Regex.scan(~r/^```elixir\n(.+?)^```/ms, markdown, capture: :all_but_first)
3 = length(examples)
for [code] <- examples, do: {:ok, _} = Code.eval_string(code, [], file: "README.md")
{:ok, record} = DITCSet.new("local", "workers", "1")
{:ok, bytes} = DITCSet.Codec.encode(record)

{:ok, ^record} =
  DITCSet.Codec.decode(bytes, {"local", "workers", "1"}, :record, fn ^bytes, _, :record -> :ok end)

IO.puts("Clean path dependency, all walkthroughs and local wire round trip passed")
