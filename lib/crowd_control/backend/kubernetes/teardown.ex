defmodule CrowdControl.Backend.Kubernetes.Teardown do
  @moduledoc false

  require Logger

  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Policy
  alias CrowdControl.Backend.Kubernetes.Services
  alias CrowdControl.Backend.Kubernetes.Status

  # How long past a drained Pod's grace `destroy/1` waits to see it gone
  # before giving up on deleting its NetworkPolicy, and the GET backoff.
  # `:destroy_margin_ms` overrides the margin (mainly for tests).
  @destroy_margin_ms 10_000
  @gone_poll_first_ms 100
  @gone_poll_max_ms 1_000

  def destroy(%Kubernetes{pod_name: nil}), do: :ok

  # Map.get rather than the struct fields: a handle persisted before services
  # existed comes back from the Store without the keys.
  #
  # Any retained Pod or failed object delete keeps the cleanup record for
  # retry. Continue with the other independent deletes before returning.
  #
  # Full teardown targets all derived names; rollback targets only objects
  # acquired by this attempt. As in `Policy.delete_managed_policy/1`, a 404
  # is success. Never read `config[:services]` to choose names: a handle
  # `list_live/1` rebuilt carries the caller's config, not the provisioning
  # one. The refs come off the sandbox Pod's annotation instead, and every
  # name derived from them is one this backend minted.
  #
  # The order is invariant 5: a service the sandbox Pod can reach outlives it.
  # The sandbox reaches a `:separate` service exactly when that service is on
  # `sbx` — its policy and the service's admit each other on no other
  # network — and a drained `:pod` sidecar keeps shipping to it for the whole
  # drain, so a `:separate` Pod on `sbx` is DELETEd only once the sandbox
  # Pod's wait is over (its 404, or its deadline: as before, a sandbox not
  # confirmed gone keeps only its own policy). A sandbox whose own DELETE
  # failed and that may still be running (phase `Running` or `Unknown`, or a
  # GET that failed) may run for as long as it likes, so its `sbx` services
  # are not DELETEd at all — Pod, Service and NetworkPolicy, which share a
  # name — and a later `destroy/1` (the reaper's orphan pass, which reads the
  # refs off the sandbox Pod again) or the sweep removes them once it is
  # gone. A failed DELETE of a sandbox that is finished or gone deletes them
  # as for a deleted one, and so does one of a sandbox still `Pending` (or
  # with no phase yet): its in-Pod sidecars may already run, but its agent
  # has not started, and losing the services fails closed — reachability,
  # never posture; its deny-all stays — while keeping them would leave them
  # for good beside a Pod stuck `Pending` (`ImagePullBackOff`), which
  # nothing else reaps.
  # Every other `:separate` Pod is DELETEd with the sandbox Pod, and all the
  # waits overlap: each runs against its own deadline from its own DELETE. A
  # NetworkPolicy goes only once its own Pod is gone, and the derived
  # Services, ConfigMaps and Secrets after every wait.
  def destroy(%Kubernetes{} = handle), do: destroy_objects(handle, :all)

  def destroy_objects(%Kubernetes{pod_name: name} = handle, owned) do
    config = handle.config
    refs = Map.get(handle, :services) || []
    sandbox_service? = (Map.get(handle, :sandbox_ports) || []) != []
    objects = Services.derived_objects(handle.session_key, refs, sandbox_service?)
    objects = rollback_targets(objects, owned)
    {pods, others} = Enum.split_with(objects, &match?({:pod, _name, _grace, _reach}, &1))
    {reached, unreached} = Enum.split_with(pods, &match?({:pod, _name, _grace, :sbx}, &1))

    # Grace 0 unless a `:pod` sidecar is drained: a log shipper SIGKILLed
    # mid-flush loses the transcript's tail. See `Kubernetes.Drain`.
    grace = Services.sandbox_grace(refs)
    started = System.monotonic_time(:millisecond)

    state =
      if target?(owned, {:pod, name}),
        do: start_pod_delete(config, name, grace),
        else: :gone

    unreached = start_pod_deletes(config, unreached)
    running? = still_running?(config, name, state, gone_deadline(config, started, grace))

    {reached, kept} = reached_after(config, name, state, reached)

    running =
      for {pod, pod_state, deadline} <- unreached ++ reached,
          still_running?(config, pod, pod_state, deadline),
          into: MapSet.new(),
          do: pod

    objects_deleted? = delete_derived_objects(config, others, kept, running)

    # The Pod's only NetworkPolicy. Without it a Pod is non-isolated, i.e.
    # allow-all, so it goes only once the Pod has.
    policy = finish_policy(handle, owned, running?)
    cleanup_result(objects_deleted?, policy, running?, running)
  end

  defp finish_policy(%{pod_name: name} = handle, owned, running?) do
    cond do
      not target?(owned, {:network_policy, Policy.policy_name(name)}) -> :ok
      running? -> keep_policy(name)
      true -> Policy.delete_managed_policy(handle)
    end
  end

  defp cleanup_result(true, :ok, false, running) do
    if MapSet.size(running) == 0, do: :ok, else: {:error, {:k8s, :cleanup_incomplete}}
  end

  defp cleanup_result(_, _, _, _) do
    {:error, {:k8s, :cleanup_incomplete}}
  end

  # Don't short-circuit: finish every independent delete, even after a failure.
  defp delete_derived_objects(config, objects, kept, running) do
    for object <- objects, not kept?(object, kept), reduce: true do
      deleted? -> delete_unless_running(config, object, running) == :ok and deleted?
    end
  end

  defp target?(:all, _object), do: true
  defp target?(owned, object), do: object in owned

  defp rollback_targets(objects, :all), do: objects

  defp rollback_targets(objects, owned) do
    Enum.filter(objects, fn
      {:pod, name, _, _} -> {:pod, name} in owned
      object -> object in owned
    end)
  end

  # A drained `:separate` Pod is held to the sandbox's rule: its own
  # NetworkPolicy (the same name) goes only once it is gone, so its deadline
  # starts at its own DELETE.
  defp start_pod_deletes(config, pods) do
    for {:pod, name, grace, _reach} <- pods do
      started = System.monotonic_time(:millisecond)
      {name, start_pod_delete(config, name, grace), gone_deadline(config, started, grace)}
    end
  end

  # The `sbx` services once the sandbox's DELETE is sent: kept, with their
  # names, only while a sandbox whose DELETE failed may still be running and
  # reaching them; otherwise DELETEd as for a deleted sandbox. One read of
  # its phase, no wait, and none at all when there is nothing to keep.
  defp reached_after(_config, _sandbox, _state, []), do: {[], MapSet.new()}

  defp reached_after(config, sandbox, :running, reached) do
    case API.get_pod(config, sandbox) do
      {:ok, pod} ->
        reached_by_phase(config, sandbox, Status.phase(pod), reached)

      {:error, {:k8s, {:not_found, _}}} ->
        {start_pod_deletes(config, reached), MapSet.new()}

      {:error, _unreadable} ->
        {[], keep_reached(sandbox, reached)}
    end
  end

  defp reached_after(config, _sandbox, _state, reached),
    do: {start_pod_deletes(config, reached), MapSet.new()}

  # Not started yet, or done: its agent cannot reach them. `Running`,
  # `Unknown` (its node is unreachable, so it may well run on) and any phase
  # this code does not know keep them.
  defp reached_by_phase(config, _sandbox, phase, reached)
       when phase in [nil, "Pending", "Succeeded", "Failed"],
       do: {start_pod_deletes(config, reached), MapSet.new()}

  defp reached_by_phase(_config, sandbox, _phase, reached),
    do: {[], keep_reached(sandbox, reached)}

  # `:gone` when the Pod no longer exists, or was deleted with no grace (the
  # kubelet SIGKILLs it at once, and its objects go straight after, as they
  # always have); `:terminating` when it was deleted with a grace period and
  # still runs it out; `:running` when the delete failed, so nothing it relies
  # on may be deleted either.
  defp start_pod_delete(config, name, grace) do
    case API.delete_pod(config, name, grace) do
      {:ok, _} when grace > 0 ->
        :terminating

      {:ok, _} ->
        :gone

      {:error, {:k8s, {:not_found, _}}} ->
        :gone

      {:error, reason} ->
        Logger.warning("Kubernetes destroy failed for #{name}: #{inspect(reason)}")
        :running
    end
  end

  defp gone_deadline(config, started, grace),
    do: started + grace * 1_000 + destroy_margin(config)

  defp destroy_margin(config), do: config[:destroy_margin_ms] || @destroy_margin_ms

  defp still_running?(_config, _name, :gone, _deadline), do: false
  defp still_running?(_config, _name, :running, _deadline), do: true

  defp still_running?(config, name, :terminating, deadline),
    do: not await_gone(config, name, deadline)

  # Polls rather than watches: a GET answers "gone" with a 404 whatever the
  # API server's watch support, and the Pod lingers for seconds, not
  # milliseconds, so a short backoff costs a handful of requests.
  defp await_gone(config, name, deadline, wait \\ @gone_poll_first_ms) do
    case API.get_pod(config, name) do
      {:error, {:k8s, {:not_found, _}}} ->
        true

      _still_there_or_unknown ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining > 0 do
          Process.sleep(min(wait, remaining))
          await_gone(config, name, deadline, min(wait * 2, @gone_poll_max_ms))
        else
          false
        end
    end
  end

  defp keep_policy(name) do
    Logger.warning(
      "Kubernetes destroy: #{name} is not confirmed gone; its NetworkPolicy stays " <>
        "until it is, and the reaper's orphan sweep deletes it then"
    )
  end

  # ConfigMaps and Secrets are not kept: a kept `:separate` Pod
  # (`restartPolicy: Never`) keeps the env it loaded, and the kubelet keeps a
  # deleted ConfigMap's last projection. The sandbox's own `:pod` sidecars
  # (`restartPolicy: Always`) cannot restart once their Secret is gone, which
  # fails closed.
  defp keep_reached(sandbox, pods) do
    names = for {:pod, pod, _grace, _reach} <- pods, do: pod

    Logger.warning(
      "Kubernetes destroy: #{sandbox} could not be deleted and may still be running, " <>
        "so the services it can reach stay (#{Enum.join(names, ", ")}); the reaper's " <>
        "next destroy or its orphan sweep removes them once it is gone"
    )

    MapSet.new(names)
  end

  defp kept?({kind, name}, kept) when kind in [:service, :network_policy], do: name in kept
  defp kept?(_object, _kept), do: false

  defp delete_unless_running(config, {:network_policy, name} = object, running) do
    if name in running, do: keep_policy(name), else: delete_logged(config, object)
  end

  defp delete_unless_running(config, object, _running), do: delete_logged(config, object)

  defp delete_logged(config, object) do
    case delete_object(config, object) do
      {:ok, _} ->
        :ok

      {:error, {:k8s, {:not_found, _}}} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Kubernetes destroy: #{inspect(object)} not deleted; " <>
            "the reaper's orphan sweep will retry it"
        )

        {:error, reason}
    end
  end

  def delete_object(config, {:pod, name, grace}), do: API.delete_pod(config, name, grace)
  def delete_object(config, {:service, name}), do: API.delete_service(config, name)
  def delete_object(config, {:network_policy, name}), do: API.delete_network_policy(config, name)
  def delete_object(config, {:config_map, name}), do: API.delete_config_map(config, name)
  def delete_object(config, {:secret, name}), do: API.delete_secret(config, name)
end
