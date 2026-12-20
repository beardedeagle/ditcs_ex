%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{included: ~w(lib/ test/ bench/ scripts/ mix.exs .credo.exs .formatter.exs)}
    }
  ]
}
