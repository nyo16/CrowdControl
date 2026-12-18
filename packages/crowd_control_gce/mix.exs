defmodule CrowdControlGce.MixProject do
  use Mix.Project

  @source_url "https://github.com/nyo16/CrowdControl"
  @directory "packages/crowd_control_gce"

  def project do
    [
      app: :crowd_control_gce,
      version: "0.1.0",
      elixir: "~> 1.19",
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: deps(),
      description: "Google Compute Engine VM provider for CrowdControl sandboxd sessions.",
      package: [
        licenses: ["Apache-2.0"],
        maintainers: ["Niko Maroulis"],
        links: %{
          "GitHub" => "#{@source_url}/tree/master/#{@directory}",
          "Provider guide" => "#{@source_url}/blob/master/docs/providers.md"
        },
        files: ~w(lib mix.exs README.md LICENSE)
      ],
      docs: [
        main: "readme",
        extras: ["README.md"],
        source_url: @source_url,
        source_ref: "master",
        source_url_pattern: "#{@source_url}/blob/master/#{@directory}/%{path}#L%{line}"
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :ssh]]

  # Both Hex tasks must see the published requirement. Publishing also runs ExDoc.
  def cli, do: [preferred_envs: ["hex.build": :prod, "hex.publish": :docs]]

  defp deps do
    [
      core(),
      {:gcp_compute, "~> 0.3"},
      {:ex_doc, "~> 0.34", only: [:dev, :docs], runtime: false}
    ]
  end

  defp core do
    if Mix.env() in [:dev, :test] and
         File.regular?(Path.expand("../../lib/crowd_control.ex", __DIR__)) do
      {:crowd_control, path: "../.."}
    else
      # Older releases already define CrowdControl.Provider.Gce.
      {:crowd_control, "~> 0.6"}
    end
  end
end
