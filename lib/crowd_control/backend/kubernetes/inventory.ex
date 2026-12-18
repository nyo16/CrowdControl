defmodule CrowdControl.Backend.Kubernetes.Inventory do
  @moduledoc false

  require Logger

  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Sandbox
  alias CrowdControl.Backend.Kubernetes.Status
  alias CrowdControl.Backend.Kubernetes.Teardown
  alias CrowdControl.Store

  def list_live(opts) do
    owner = opts[:owner] || Store.owner_id()

    # Scoped to this owner, never global: an unscoped list would let one node's
    # reaper destroy another node's Pods. The selector is the hash; the raw
    # owner comes back off the annotation so Reaper.owned_by?/3 can re-check it.
    #
    # `role!=service`: a service Pod carries the same owner and session labels
    # as its sandbox, and reported as live it would be "reattached" to, or
    # destroyed as an orphan sandbox. `!=` rather than `=sandbox` so a sandbox
    # created before the role label existed still matches.
    selectors = [
      {"crowd_control.owner_hash", Sandbox.owner_label(owner)},
      {"crowd_control.role", {:ne, "service"}}
    ]

    case API.list_all(opts, nil, label_selectors: selectors) do
      {:ok, pods} ->
        {:ok,
         pods
         |> Enum.filter(&(Status.phase(&1) == "Running"))
         |> Enum.map(&Sandbox.handle_from_pod(&1, opts, owner))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def list_inventory(opts) do
    with {:ok, live} <- list_live(opts) do
      {:ok, live, inventory_matcher(opts)}
    end
  end

  defp inventory_matcher(opts) do
    namespace = API.namespace(opts)
    cluster = Sandbox.cluster_id(opts)

    fn
      %Kubernetes{namespace: ^namespace} = handle ->
        case Map.get(handle, :cluster_id) || Sandbox.legacy_cluster_id(handle.config) do
          nil -> :live_only
          ^cluster -> {:ok, %{handle | config: opts}}
          _ -> :skip
        end

      _ ->
        :skip
    end
  end

  def sweep_orphans(config) do
    owner = config[:owner] || Store.owner_id()
    by_owner = [{"crowd_control.owner_hash", Sandbox.owner_label(owner)}]
    by_role = &(by_owner ++ [{"crowd_control.role", &1}])

    with {:ok, pods} <- API.list_all(config, nil, label_selectors: by_owner),
         {:ok, services} <- API.list_services(config, by_role.("service")),
         {:ok, policies} <- API.list_network_policies(config, by_owner),
         {:ok, config_maps} <- API.list_config_maps(config, by_role.("service-config")),
         {:ok, secrets} <- API.list_secrets(config, by_role.("service-secret")) do
      {service_pods, sandboxes} = Enum.split_with(pods, &(role(&1) == "service"))
      {live_sandboxes, finished} = Enum.split_with(sandboxes, &live_sandbox?/1)
      live = live_sandboxes ++ Enum.filter(service_pods, &terminating?/1)
      live = MapSet.new(live, &session_of/1)
      floor = Sandbox.provision_timeout(config) + Sandbox.orphan_margin(config)
      now = System.system_time(:millisecond)

      # Finished sandbox Pods last: while one exists, a new provision reusing
      # its session key cannot create its own Pod (a 409), so nothing this
      # pass listed earlier — the session's deny-all, its services — can
      # belong to a Pod that runs while it is deleted.
      swept =
        (Enum.map(service_pods, &{:pod, &1}) ++
           Enum.map(services, &{:service, &1}) ++
           Enum.map(
             Enum.filter(policies, &(role(&1) in ["service", "sandbox"])),
             &{:network_policy, &1}
           ) ++
           Enum.map(config_maps, &{:config_map, &1}) ++
           Enum.map(secrets, &{:secret, &1}) ++
           Enum.map(finished, &{:sandbox, &1}))
        |> Enum.filter(&orphan?(&1, live, owner, floor, now))
        |> Enum.count(&sweep_object(config, &1))

      {:ok, swept}
    end
  end

  defp role(object), do: get_in(object, ["metadata", "labels", "crowd_control.role"])
  defp session_of(object), do: get_in(object, ["metadata", "labels", "crowd_control.session"])

  # A Pod with no phase yet has only just been created: live, not terminal. A
  # Pod being deleted is live too, until it is gone: it is still running out
  # its grace period, and deleting its NetworkPolicy now would hand it the
  # cluster's default allow-all for the rest of it. A finished sandbox Pod
  # that is not being deleted is the sweep's to delete.
  defp live_sandbox?(pod),
    do: terminating?(pod) or Status.phase(pod) not in ["Succeeded", "Failed"]

  defp terminating?(pod), do: get_in(pod, ["metadata", "deletionTimestamp"]) != nil

  defp orphan?({kind, object}, live, owner, floor, now) do
    session = session_of(object)
    annotated = get_in(object, ["metadata", "annotations", "crowd_control.owner"])
    age = orphan_age(kind, object)

    cond do
      not is_binary(session) or MapSet.member?(live, session) ->
        false

      annotated != owner ->
        Logger.warning(
          "Kubernetes sweep: refusing #{inspect(get_in(object, ["metadata", "name"]))} — " <>
            "owner #{inspect(annotated)} does not match #{inspect(owner)}"
        )

        false

      # Unknown age is young: a missed sweep costs one interval, a wrong one
      # breaks a session that is still provisioning.
      is_nil(age) ->
        false

      true ->
        age >= floor and now >= Sandbox.stamped_sweep_after(object)
    end
  end

  # A finished sandbox Pod counts from when it finished, not from when it was
  # created: after a long session its creation is far past the floor, while
  # the session may still be reading its exit code.
  defp orphan_age(:sandbox, pod), do: finished_age(pod) || object_age(pod)
  defp orphan_age(_kind, object), do: object_age(object)

  # Since the last of its containers, init containers included, terminated;
  # `nil` when none says when.
  defp finished_age(pod) do
    ["containerStatuses", "initContainerStatuses"]
    |> Enum.flat_map(&(pod |> get_in(["status", &1]) |> List.wrap()))
    |> Enum.map(&timestamp_age(get_in(&1, ["state", "terminated", "finishedAt"])))
    |> Enum.reject(&is_nil/1)
    |> Enum.min(fn -> nil end)
  end

  # The label where this backend set one (the same clock `age_ms/1` reads),
  # else the API server's own `creationTimestamp` — ConfigMaps carry only that.
  defp object_age(object) do
    Sandbox.parse_age(get_in(object, ["metadata", "labels", "crowd_control.created_at"])) ||
      timestamp_age(get_in(object, ["metadata", "creationTimestamp"]))
  end

  defp timestamp_age(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, created, _offset} ->
        max(DateTime.diff(DateTime.utc_now(), created, :millisecond), 0)

      _ ->
        nil
    end
  end

  defp timestamp_age(_timestamp), do: nil

  defp sweep_object(config, {kind, object}) do
    name = get_in(object, ["metadata", "name"])

    # A finished sandbox Pod runs nothing, so grace 0 costs it nothing.
    target =
      case kind do
        pod when pod in [:pod, :sandbox] -> {:pod, name, 0}
        other -> {other, name}
      end

    Logger.info("Kubernetes sweep: deleting orphaned #{kind} #{name}")

    case Teardown.delete_object(config, target) do
      {:ok, _} -> true
      {:error, {:k8s, {:not_found, _}}} -> true
      {:error, _reason} -> false
    end
  end

  def age_ms(%Kubernetes{pod_name: name} = handle) when is_binary(name) do
    case API.get_pod(handle.config, name) do
      {:ok, pod} ->
        Sandbox.parse_age(get_in(pod, ["metadata", "labels", "crowd_control.created_at"]))

      {:error, _reason} ->
        nil
    end
  end

  def age_ms(%Kubernetes{}), do: nil
end
