defmodule DITCSet.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/beardedeagle/ditcs_ex"
  @guides ~w(guides/causality.md guides/ownership.md guides/wire_formats.md guides/performance.md CONFORMANCE.md)

  def project do
    [
      app: :ditcset,
      version: @version,
      elixir: "~> 1.17",
      elixirc_options: [warnings_as_errors: true],
      elixirc_paths: elixirc_paths(Mix.env()),
      description:
        "Dotted Interval Tree Clock Sets for multi-value records with changing writers.",
      source_url: @source_url,
      package: package(),
      docs: docs(),
      deps: deps(),
      aliases: ["ci.check": ["cmd just check"], precommit: ["cmd just ci-elixir"]],
      test_coverage: [ignore_modules: [Oracle, FaultAdapter]],
      dialyzer: [flags: [:error_handling, :extra_return, :unmatched_returns]]
    ]
  end

  def application, do: [extra_applications: []]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:stream_data, "~> 1.4", only: :test},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: :dev, runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      name: "ditcset",
      licenses: ["Apache-2.0"],
      files:
        ~w(lib mix.exs .formatter.exs README.md CHANGELOG.md DISTRIBUTION.md LICENSE CITATION.cff) ++
          @guides,
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/v#{@version}/CHANGELOG.md",
        "Specification" => "https://github.com/beardedeagle/ditcs"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md"] ++ @guides ++ ["DISTRIBUTION.md", "CHANGELOG.md"],
      groups_for_modules: [
        Records: [DITCSet, DITCSet.Token, DITCSet.Codec],
        Allocation: [DITCSet.Clock, DITCSet.Clock.Snapshot],
        Commitment: [
          DITCSet.Commit,
          DITCSet.Commit.Proposal,
          DITCSet.Commit.Outcome,
          DITCSet.Adapter
        ]
      ]
    ]
  end
end
