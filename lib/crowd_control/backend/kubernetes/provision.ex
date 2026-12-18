defmodule CrowdControl.Backend.Kubernetes.Provision do
  @moduledoc false

  require Logger

  alias CrowdControl.Backend.FlowControl
  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.Acquisition
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Files
  alias CrowdControl.Backend.Kubernetes.Pod
  alias CrowdControl.Backend.Kubernetes.Policy
  alias CrowdControl.Backend.Kubernetes.Sandbox
  alias CrowdControl.Backend.Kubernetes.Secrets
  alias CrowdControl.Backend.Kubernetes.Services
  alias CrowdControl.Backend.Kubernetes.Status
  alias CrowdControl.Backend.Kubernetes.Teardown
  alias CrowdControl.Store

  require Status

  def provision(opts) do
    with :ok <- ensure_kubereq!(),
         :ok <- FlowControl.validate(opts),
         :ok <- Policy.validate_network!(opts),
         :ok <- Pod.validate_runtime!(opts),
         {:ok, image} <- fetch_image(opts),
         session_key = opts[:session_key] || Store.new_key(),
         {:ok, pod_name} <- Sandbox.pod_name(session_key),
         {:ok, namespace} <- resolve_namespace(opts) do
      handle = Sandbox.new_handle(opts, session_key, pod_name, namespace, image)
      # Every gate before the first request: they cost nothing, and everything
      # below them talks to the cluster. The version gate is the first request
      # (a GET), the enforcement probe the first object, and only then does
      # anything of the session's own exist.
      with :ok <- Pod.validate_volumes(handle),
           {:ok, services, sandbox_ports} <- validate_services(handle),
           handle = %{handle | services: Services.refs(services), sandbox_ports: sandbox_ports},
           :ok <- ensure_versions(opts, Services.version_features(services)),
           :ok <- Policy.network_preflight!(handle, services),
           handle = %{handle | sweep_after_ms: Sandbox.sweep_after(opts)},
           :ok <- create_objects(handle, services) do
        {:ok, %{handle | cluster_id: Sandbox.cluster_id(opts)}}
      end
    end
  end

  defp validate_services(handle) do
    with {:ok, services} <- Services.normalize(handle.config, Pod.service_context(handle)),
         {:ok, ports} <- Services.sandbox_ports(handle.config),
         :ok <- Policy.require_posture(handle.config, services, ports) do
      {:ok, services, ports}
    end
  end

  # Each object exists before anything that refers to it: ConfigMaps and
  # Secrets before the Pods that mount or read them; every NetworkPolicy
  # before the Pod it selects, so no Pod has a moment without its policy;
  # Services before the Pods whose `hostAliases` carry their ClusterIPs;
  # service Pods Ready before the sandbox, so the agent's first request finds
  # them.
  #
  # Each step returns its updated ledger even on error. A handle describes the
  # entire plan, including resources that may already belong to another run.
  defp create_objects(handle, services) do
    state = Acquisition.new(handle.config)
    separate = Services.separate(services)

    with {:ok, state} <- create_config_maps(state, handle, services),
         {:ok, state} <- create_secrets(state, handle, services),
         {:ok, state} <- Policy.ensure_network_policy(state, handle, services),
         {:ok, state} <- create_service_policies(state, handle, services, separate),
         {:ok, state, ips} <- create_services(state, handle, separate),
         {:ok, state} <- create_service_pods(state, handle, services, separate, ips),
         {:ok, state} <- Acquisition.check(state, await_services(handle, separate)),
         {:ok, state} <- Policy.confirm_managed_policy(state, handle),
         {:ok, state, _pod} <-
           Acquisition.create(state, :pod, Pod.pod_manifest(handle, services, ips)),
         {:ok, _state} <- Acquisition.check(state, await_sandbox(handle)) do
      :ok
    else
      {:error, reason, state} ->
        _ = Teardown.destroy_objects(handle, rollback_objects(handle, state))
        {:error, reason}
    end
  end

  # The POST may have committed even if the subsequent GET failed. Leaving a
  # policy for the orphan sweep is safer than exposing a Pod we can't see.
  defp rollback_objects(handle, %{unconfirmed_pod: pod, owned: owned}) do
    policy = if pod == handle.pod_name, do: Policy.policy_name(pod), else: pod
    MapSet.delete(owned, {:network_policy, policy})
  end

  defp rollback_objects(_handle, state), do: state.owned

  defp create_config_maps(state, handle, services) do
    files = Enum.filter(services, &(&1.placement in [:pod, :separate] and &1.files != []))

    Acquisition.create_each(state, :config_map, files, fn service ->
      Files.manifest(object_session(handle), service.name, service.files)
    end)
  end

  defp create_secrets(state, handle, services) do
    env = Enum.filter(services, &(&1.placement in [:pod, :separate] and &1.env != %{}))

    Acquisition.create_each(state, :secret, env, fn service ->
      Secrets.manifest(object_session(handle), service.name, service.env)
    end)
  end

  defp object_session(handle) do
    %{
      session_key: handle.session_key,
      owner: handle.owner,
      namespace: handle.namespace,
      sweep_after_ms: handle.sweep_after_ms
    }
  end

  defp create_service_policies(state, handle, services, separate) do
    ctx = Pod.service_context(handle)

    Acquisition.create_each(state, :network_policy, separate, fn service ->
      Services.policy_manifest(ctx, service, services, handle.sandbox_ports)
    end)
  end

  # Returns `%{name => ClusterIP}`, the sandbox's own under `"sandbox"`: the
  # one value only the API server can supply, and what every `hostAliases`
  # entry is built from.
  defp create_services(state, handle, separate) do
    ctx = Pod.service_context(handle)

    sandbox =
      if handle.sandbox_ports == [],
        do: [],
        else: [{"sandbox", Services.sandbox_service_manifest(ctx, handle.sandbox_ports)}]

    fronted =
      for service <- separate, service.ports != [] do
        {service.name, Services.service_manifest(ctx, service)}
      end

    Enum.reduce_while(sandbox ++ fronted, {:ok, state, %{}}, &create_service/2)
  end

  defp create_service({name, manifest}, {:ok, state, ips}) do
    case Acquisition.create(state, :service, manifest) do
      {:ok, state, %{"spec" => %{"clusterIP" => ip}}}
      when is_binary(ip) and ip not in ["", "None"] ->
        {:cont, {:ok, state, Map.put(ips, name, ip)}}

      {:ok, state, _created} ->
        {:halt, {:error, {:k8s, {:no_cluster_ip, manifest["metadata"]["name"]}}, state}}

      {:error, _, _} = error ->
        {:halt, error}
    end
  end

  defp create_service_pods(state, handle, services, separate, ips) do
    ctx = Pod.service_context(handle)

    Acquisition.create_each(state, :pod, separate, fn service ->
      aliases = Services.host_aliases(service, services, ips)
      Services.pod_manifest(ctx, service, aliases)
    end)
  end

  # One deadline for all of them rather than one each: the orphan sweep's age
  # floor is derived from `:provision_timeout`, so the window between the
  # first service object and the sandbox Pod has to stay inside it.
  defp await_services(handle, services) do
    timeout = Sandbox.provision_timeout(handle.config)
    deadline = System.monotonic_time(:millisecond) + timeout

    Enum.reduce_while(services, :ok, fn service, :ok ->
      case await_service(handle, service, deadline) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Same shape as `await_running/1`: the watch only reports "settled", and the
  # Pod is re-read to say what it settled into.
  defp await_service(handle, service, deadline) do
    name = Services.object_name(handle.session_key, service.name)
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    task =
      Task.async(fn ->
        API.wait_until(handle.config, name, &service_settled?/1, remaining)
      end)

    case Task.yield(task, remaining + 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> classify_service(service.name, API.get_pod(handle.config, name))
      _ -> {:error, {:k8s, {:service_not_ready, {service.name, :timeout}}}}
    end
  end

  defp service_settled?(:deleted), do: true

  defp service_settled?(pod) do
    pod_ready?(pod) or Status.phase(pod) in ["Succeeded", "Failed"] or
      Status.fatal_waiting?(Status.waiting_reason(pod))
  end

  defp classify_service(name, {:ok, pod}) do
    waiting = Status.waiting_reason(pod)

    cond do
      pod_ready?(pod) -> :ok
      Status.fatal_waiting?(waiting) -> service_not_ready(name, waiting)
      Status.phase(pod) in ["Succeeded", "Failed"] -> service_not_ready(name, Status.phase(pod))
      true -> service_not_ready(name, :timeout)
    end
  end

  defp classify_service(_name, {:error, reason}), do: {:error, reason}

  defp service_not_ready(name, reason) do
    Logger.warning(
      "Kubernetes provision: service #{name} never became ready (#{inspect(reason)})"
    )

    {:error, {:k8s, {:service_not_ready, {name, reason}}}}
  end

  defp pod_ready?(pod) do
    pod
    |> get_in(["status", "conditions"])
    |> List.wrap()
    |> Enum.any?(&(&1["type"] == "Ready" and &1["status"] == "True"))
  end

  # Only diagnose a Pod whose POST succeeded. On conflict, even reading logs
  # by the planned name would disclose another session's output.
  defp await_sandbox(handle) do
    case await_running(handle) do
      :ok ->
        :ok

      {:error, reason} = error ->
        log_provision_failure(handle, reason)
        error
    end
  end

  # The diagnosis is logged rather than folded into the error term, deliberately.
  # `{:k8s, {:pod_not_ready, reason}}` is a value callers and tests match on;
  # widening it to carry a log blob would break that vocabulary and put a
  # multi-line container log inside a tuple that ends up in crash reports. A
  # human reads logs; a caller matches terms.
  defp log_provision_failure(handle, reason) do
    case diagnose(handle) do
      nil ->
        Logger.warning(
          "Kubernetes provision failed for #{handle.pod_name}: #{inspect(reason)} " <>
            "(no container output and no waiting message — the Pod never got far enough to say anything)"
        )

      detail ->
        Logger.warning(
          "Kubernetes provision failed for #{handle.pod_name}: #{inspect(reason)}\n#{detail}"
        )
    end
  end

  # Three sources, in the order that answers the most failures.
  #
  # Logs first, then the *previous* container's logs — which is the one that
  # matters for a CrashLoopBackOff, where the current container has produced
  # nothing precisely because the interesting run already ended. Then the
  # waiting message, which is the only source that says anything at all for an
  # ImagePullBackOff or an invalid image reference: no container ever started,
  # so there are no logs to read.
  defp diagnose(%Kubernetes{} = handle) do
    Enum.find_value(
      [
        fn -> logs_detail(handle, []) end,
        fn -> logs_detail(handle, previous: true) end,
        fn -> waiting_detail(handle) end,
        fn -> events_detail(handle) end
      ],
      fn source -> source.() end
    )
  end

  # Last, because logs and a waiting message are more specific when they exist.
  # But a Pod the node refused to start has neither: `FailedCreatePodSandBox`
  # lives only here. Without this, naming a `:runtime_class` the nodes do not
  # support costs `:provision_timeout` and the operator is told the Pod "never
  # got far enough to say anything" while the cluster was saying exactly why.
  defp events_detail(handle) do
    {:ok, events} = API.pod_events(handle.config, handle.pod_name)

    events
    |> Enum.filter(&(&1["type"] == "Warning"))
    |> Enum.take(-3)
    |> Enum.map(fn event ->
      "#{event["reason"]}: #{String.slice(to_string(event["message"]), 0, 300)}"
    end)
    |> case do
      [] -> nil
      lines -> "pod events:\n" <> Enum.join(lines, "\n")
    end
  end

  defp logs_detail(handle, opts) do
    label = if opts[:previous], do: "previous container logs", else: "container logs"

    case API.logs(
           handle.config,
           handle.pod_name,
           Keyword.put(opts, :container, Pod.container_name())
         ) do
      {:ok, ""} -> nil
      {:ok, text} -> "#{label}:\n#{text}"
      {:error, _reason} -> nil
    end
  end

  defp waiting_detail(handle) do
    with {:ok, pod} <- API.get_pod(handle.config, handle.pod_name),
         message when is_binary(message) and message != "" <- Status.waiting_message(pod) do
      "container is waiting: #{message}"
    else
      _ -> nil
    end
  end

  # Kubereq.wait_until/5's :timeout is a Req receive_timeout on the underlying
  # watch, NOT a deadline -- and its event loop treats a callback's
  # `{:error, _}` as truthy, i.e. as success. So the callback only reports
  # "settled", and the Pod is re-read afterwards to say what it settled into.
  # The outer Task is the actual wall clock.
  defp await_running(handle) do
    timeout = Sandbox.provision_timeout(handle.config)

    task =
      Task.async(fn -> API.wait_until(handle.config, handle.pod_name, &settled?/1, timeout) end)

    case Task.yield(task, timeout + 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} -> classify_phase(API.get_pod(handle.config, handle.pod_name))
      _ -> {:error, {:k8s, :provision_timeout}}
    end
  end

  defp settled?(:deleted), do: true

  defp settled?(pod) do
    Status.phase(pod) in ["Running", "Succeeded", "Failed"] or
      Status.fatal_waiting?(Status.waiting_reason(pod))
  end

  defp classify_phase({:ok, pod}) do
    case {Status.phase(pod), Status.waiting_reason(pod)} do
      {"Running", _} -> :ok
      {_, reason} when Status.fatal_waiting?(reason) -> {:error, {:k8s, {:pod_not_ready, reason}}}
      {"Pending", _} -> {:error, {:k8s, :provision_timeout}}
      {other, _} -> {:error, {:k8s, {:pod_not_ready, other}}}
    end
  end

  defp classify_phase({:error, reason}), do: {:error, reason}

  @doc false
  # The version gate, for the provision path to call before its first create.
  # `features` are `CrowdControl.VersionGate` features (`:pod_sidecars`,
  # `:prestop_sleep`); with none, no request is made at all, so a session that
  # asks for nothing version-dependent never pays the round trip. A failed
  # lookup is a failed gate — the floor is never assumed met.
  @spec ensure_versions(keyword(), [CrowdControl.VersionGate.feature()]) :: :ok | {:error, term()}
  def ensure_versions(config, features) do
    case CrowdControl.VersionGate.components(features) do
      [] ->
        :ok

      _components ->
        with {:ok, version} <- API.server_version(config) do
          CrowdControl.VersionGate.check(features, %{kubernetes: version})
        end
    end
  end

  defp resolve_namespace(opts) do
    {:ok, API.namespace(opts)}
  rescue
    e -> {:error, {:k8s, {:exception, Exception.message(e)}}}
  end

  defp fetch_image(opts) do
    case opts[:image] do
      image when is_binary(image) and image != "" -> {:ok, image}
      _ -> {:error, {:k8s, :image_required}}
    end
  end

  defp ensure_kubereq! do
    if Code.ensure_loaded?(Kubereq) do
      :ok
    else
      raise """
      CrowdControl.Backend.Kubernetes requires the optional :kubereq dependency.

      Add it to your deps:

          {:kubereq, "~> 0.4.4"}
      """
    end
  end
end
