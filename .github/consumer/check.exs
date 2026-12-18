# Run in a fresh project, never with the checkout's lockfile or build paths.
consumer = System.fetch_env!("CONSUMER")
http? = consumer not in ["local", "telemetry"]

for {mod, expected?} <- [
      {Req, http?},
      {Kubereq, consumer == "kubereq"},
      {GcpCompute.Config, consumer == "gcp_compute"},
      {:telemetry, consumer != "local"}
    ] do
  if Code.ensure_loaded?(mod) != expected?, do: raise("unexpected #{inspect(mod)} in #{consumer}")
end

true = CrowdControl.healthy?()
:ok = CrowdControl.Telemetry.execute([:consumer, :check], %{count: 1}, %{})

if http? do
  if consumer == "req_05" do
    true = Version.match?(to_string(Application.spec(:req, :vsn)), "~> 0.5.0")
  end

  # Actually run both adapter shapes. A module can compile against an older
  # Req even though the first request will try to call it as a function.
  defmodule Inventory do
    def run(%{method: :get, url: %{path: "/containers/json"}} = req) do
      {req, Req.Response.new(status: 200, body: [%{"Id" => "sandbox"}])}
    end
  end

  for adapter <- [Inventory, &Inventory.run/1] do
    {:ok, [%{container_id: "sandbox"}]} =
      CrowdControl.Backend.Docker.list_live(
        req_adapter: adapter,
        docker_host: "http://cc.invalid"
      )
  end
end

if consumer == "kubereq" do
  kubeconfig =
    Kubereq.Kubeconfig.new!(
      current_context: "test",
      current_cluster: %{"server" => "https://cc.invalid"},
      current_user: %{},
      current_namespace: "test",
      contexts: [],
      clusters: [],
      users: []
    )

  adapter = fn req -> {req, Req.Response.new(status: 200, body: %{"items" => []})} end

  {:ok, []} =
    CrowdControl.Backend.Kubernetes.list_live(kubeconfig: kubeconfig, req_adapter: adapter)
end

if consumer == "gcp_compute" do
  {:ok, %{project: "example-project"}} =
    CrowdControl.Provider.Gce.API.config(
      project: "example-project",
      zone: "us-central1-a",
      token_provider: {GcpCompute.TokenProvider.Static, "offline"}
    )
end
