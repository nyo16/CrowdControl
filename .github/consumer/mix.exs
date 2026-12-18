defmodule Consumer.MixProject do
  use Mix.Project

  def project do
    core = {:crowd_control, path: System.fetch_env!("GITHUB_WORKSPACE")}
    deps = [core | optional(System.fetch_env!("CONSUMER"))]
    [app: :consumer, version: "0.0.0", elixir: "~> 1.19", deps: deps]
  end

  defp optional("local"), do: []
  defp optional("telemetry"), do: [{:telemetry, "~> 1.0"}]
  defp optional("req_05"), do: [{:req, "~> 0.5.0"}]
  defp optional("req"), do: [{:req, "~> 0.7"}]
  defp optional("kubereq"), do: [{:kubereq, "~> 0.4.5"}]
  defp optional("gcp_compute"), do: [{:gcp_compute, "~> 0.3"}]
end
