# Check the payload in memory before writing any paths to disk.
config = Mix.Project.config()
archive = "#{config[:app]}-#{config[:version]}.tar"
{:ok, entries} = :erl_tar.extract(String.to_charlist(archive), [:memory])
{_, contents} = List.keyfind(entries, ~c"contents.tar.gz", 0)
{:ok, files} = :erl_tar.extract({:binary, contents}, [:compressed, :memory])

expected =
  Path.wildcard("lib/**/*.ex") ++
    config[:docs][:extras] ++ ~w(.formatter.exs mix.exs LICENSE CITATION.cff)

actual = Enum.map(files, fn {name, _} -> List.to_string(name) end)

unless Enum.sort(actual) == Enum.sort(expected) do
  Mix.raise("Missing #{inspect(expected -- actual)}, unexpected #{inspect(actual -- expected)}")
end

[destination] = System.argv()

for {name, bytes} <- files do
  unless bytes == File.read!(name), do: Mix.raise("Source mismatch for #{name}")
  path = Path.join(destination, List.to_string(name))
  File.mkdir_p!(Path.dirname(path))
  File.write!(path, bytes, [:exclusive])
end

IO.puts("Verified #{length(files)} files in #{archive}")
