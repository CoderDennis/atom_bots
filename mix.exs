defmodule AtomBots.MixProject do
  use Mix.Project

  def project do
    [
      app: :atom_bots,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  # No :logger here: Elixir's Logger doesn't exist on AtomVM.
  def application do
    [extra_applications: []]
  end

  # BB and Spark only run at compile time, on the laptop. They never go on the ESP32.
  defp deps do
    [
      {:bb, "~> 0.31.2", runtime: false},
      {:exatomvm, git: "https://github.com/atomvm/ExAtomVM/", runtime: false}
    ]
  end
end
