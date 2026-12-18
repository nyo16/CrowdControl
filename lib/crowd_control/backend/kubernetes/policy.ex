defmodule CrowdControl.Backend.Kubernetes.Policy do
  @moduledoc false

  require Logger

  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.Acquisition
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Pod
  alias CrowdControl.Backend.Kubernetes.Sandbox
  alias CrowdControl.Backend.Kubernetes.Services
  alias CrowdControl.Backend.Kubernetes.Status
  alias CrowdControl.Backend.Shell

  require Status

  @default_probe_image "busybox:1.36"

  # Services exist to be reached across a boundary, and the sandbox's side of
  # that boundary is its `:network`. Leaving it out is the same refusal as
  # leaving it out beside a `:proxy_url`.
  def require_posture(config, services, ports) do
    if config[:network] == nil and (services != [] or ports != []),
      do: {:error, {:k8s, :network_policy_required}},
      else: :ok
  end

  # The readiness wait can outlast the reaper's own floor, and a sweep that
  # misjudged the session then deletes its `<pod>-deny-all` — after which the
  # sandbox Pod would start with no policy at all. So it is asked for once
  # more, last thing before the Pod.
  def confirm_managed_policy(state, handle) do
    case handle.config[:network] do
      :deny_all -> verify_managed_policy(state, policy_name(handle.pod_name))
      _ -> {:ok, state}
    end
  end

  defp verify_managed_policy(state, name) do
    case API.get_network_policy(state.config, name) do
      {:ok, policy} ->
        if Acquisition.ours?(state, policy), do: {:ok, state}, else: missing_policy(state, name)

      {:error, {:k8s, {:not_found, _}}} ->
        missing_policy(state, name)

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # A replacement is neither our boundary nor ours to delete.
  defp missing_policy(state, name) do
    owned = MapSet.delete(state.owned, {:network_policy, name})
    {:error, {:k8s, {:policy_missing, name}}, %{state | owned: owned}}
  end

  # --- network posture ---

  @doc false
  # Deliberately never infers a posture. A Kubernetes Pod always has cluster
  # networking -- there is no equivalent of Docker's `NetworkMode: "none"` -- so
  # picking one silently in exactly the scenario SECURITY.md warns about is
  # worse than refusing to start.
  @spec validate_network!(keyword()) :: :ok | {:error, term()}
  def validate_network!(config) do
    case config[:network] do
      :deny_all ->
        :ok

      {:policy, name} when is_binary(name) ->
        :ok

      :unrestricted ->
        :ok

      nil ->
        if config[:proxy_url] || config[:api_url] do
          {:error, {:k8s, :network_policy_required}}
        else
          :ok
        end

      other ->
        {:error, {:k8s, {:invalid_network, other}}}
    end
  end

  def ensure_network_policy(state, handle, services) do
    case handle.config[:network] do
      :deny_all ->
        case Acquisition.create(state, :network_policy, network_policy_manifest(handle, services)) do
          {:ok, state, _policy} -> {:ok, state}
          {:error, _, _} = error -> error
        end

      {:policy, name} ->
        Acquisition.check(state, assert_policy_exists(handle.config, name))

      _ ->
        {:ok, state}
    end
  end

  # Assert the caller's claim rather than trusting it. A named policy that does
  # not exist is a sandbox with no boundary at all.
  defp assert_policy_exists(config, name) do
    case API.get_network_policy(config, name) do
      {:ok, _} -> :ok
      {:error, {:k8s, {:not_found, _}}} -> {:error, {:k8s, {:policy_missing, name}}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Deliberately NOT gated on `config[:network] == :deny_all`, which is how this
  # leaked. A handle rebuilt by `list_live/1` carries the *caller's* config
  # (`handle_from_pod/3`), not the config the sandbox was provisioned with — so
  # every reaper-driven teardown, and every `destroy_all/1`-style cleanup, saw
  # `config[:network] == nil`, skipped this, and left the NetworkPolicy behind
  # for good.
  #
  # Unconditional is also safe rather than merely convenient: the only name this
  # can ever delete is `<pod_name>-deny-all`, which is derived from a Pod name we
  # minted, so it is ours by construction. A caller-supplied
  # `network: {:policy, name}` is never touched, and a 404 for a policy that was
  # never created is success.
  def delete_managed_policy(%Kubernetes{config: config} = handle) do
    case API.delete_network_policy(config, policy_name(handle.pod_name)) do
      {:ok, _} -> :ok
      {:error, {:k8s, {:not_found, _}}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def policy_name(pod_name), do: pod_name <> "-deny-all"

  @doc false
  @spec network_policy_manifest(Kubernetes.t(), [CrowdControl.Service.t()]) :: map()
  def network_policy_manifest(%Kubernetes{} = handle, services \\ []) do
    %{
      "apiVersion" => "networking.k8s.io/v1",
      "kind" => "NetworkPolicy",
      "metadata" => %{
        "name" => policy_name(handle.pod_name),
        "namespace" => handle.namespace,
        "labels" => %{
          "crowd_control.session" => handle.session_key,
          "crowd_control.owner_hash" => Sandbox.owner_label(handle.owner),
          "crowd_control.role" => "sandbox"
        },
        # What `Inventory.sweep_orphans/1` checks before deleting: the policy exists
        # before the sandbox Pod, so a crash between them orphans it too.
        "annotations" => Sandbox.object_annotations(handle)
      },
      # Empty rule lists under both policy types is the canonical deny-all: the
      # Pod is selected, so the default-allow no longer applies, and nothing is
      # permitted back in. Services add only named allows — egress to each peer
      # on `sbx` on its ports, ingress from them to `:sandbox_ports` — and never
      # kube-dns; see `Services.sandbox_rules/3`.
      #
      # `role: sandbox` in the selector is load-bearing: service Pods carry the
      # same session label, and a policy selecting them too would deny-all the
      # browser and the proxy on top of their own policies.
      "spec" =>
        Map.merge(
          %{
            "podSelector" => %{
              "matchLabels" => %{
                "crowd_control.session" => handle.session_key,
                "crowd_control.role" => "sandbox"
              }
            },
            "policyTypes" => ["Ingress", "Egress"]
          },
          Services.sandbox_rules(Pod.service_context(handle), services, handle.sandbox_ports)
        )
    }
  end

  # A declaration is not enforcement. Any API server accepts a NetworkPolicy
  # object; only a CNI with a policy controller acts on one, and possibly not
  # on every path (OrbStack enforces pod-to-pod and internet policy but lets a
  # deny-all Pod reach the API server) -- so a `:deny_all` sandbox there would
  # report a boundary that does not hold. Prove it once per cluster, cache the
  # answer either way, and refuse to start if it is absent.
  #
  # A `:separate` service's posture is its own NetworkPolicy, so it needs the
  # same proof whatever the sandbox's `:network` is.
  def network_preflight!(%Kubernetes{config: config}, services) do
    cond do
      config[:network_probe] == false -> :ok
      config[:network] == :deny_all -> check_enforcement(config)
      Services.separate(services) != [] -> check_enforcement(config)
      true -> :ok
    end
  end

  defp check_enforcement(config) do
    # :persistent_term, per VM, keyed by cluster: a cluster does not grow a CNI
    # policy controller mid-run, and a VM restart re-probing once is the correct
    # cost. No supervision, free reads.
    # Keep the cache key stable across backend upgrades.
    key = {Kubernetes, :netpol_enforced, API.cluster_url(config)}

    case :persistent_term.get(key, :unknown) do
      true -> :ok
      false -> {:error, {:k8s, :network_policy_not_enforced}}
      :unknown -> probe_and_cache(config, key)
    end
  end

  defp probe_and_cache(config, key) do
    case run_enforcement_probe(config) do
      {:ok, enforced?} ->
        :persistent_term.put(key, enforced?)
        enforcement_result(enforced?)

      # Inconclusive is never cached: a probe that could not run says nothing
      # about the cluster, and caching it would make one flaky minute permanent.
      {:error, reason} ->
        {:error, reason}
    end
  end

  defp enforcement_result(true), do: :ok
  defp enforcement_result(false), do: {:error, {:k8s, :network_policy_not_enforced}}

  # Guarded run first, control only when needed.
  #
  # Ordering matters for cost and for strictness. On a cluster that enforces
  # nothing the guarded fetch simply succeeds, which is conclusive on its own —
  # one Pod, no control. Only a *failed* guarded run is ambiguous, and that is
  # when the control earns its keep.
  #
  # Two independent things must both hold before enforcement is believed, because
  # each rules out a different false positive:
  #
  #   * the guarded container actually RAN and exited non-zero. A Pod that never
  #     started (scheduling, image pull) also reports phase `Failed`, and reading
  #     that as "blocked by policy" is how this reported enforcement on a cluster
  #     with no policy controller at all.
  #   * the same fetch succeeds with no policy in place. That rules out a broken
  #     network, an unreachable probe URL, and a wget that fails for its own
  #     reasons.
  #
  # Anything else is inconclusive, and inconclusive is never cached and never
  # treated as enforcement.
  defp run_enforcement_probe(config) do
    suffix = 6 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    # A probe that was killed rather than returning left its Pods and its
    # NetworkPolicy behind: `probe_egress/3` cleans up in `after`, and `after`
    # does not run when the process is *killed* — which is exactly what ExUnit
    # does on a timeout, and what a supervisor does on a shutdown. Nothing else
    # would ever remove them: the objects carry no owner hash, so neither the
    # Reaper nor any owner-scoped cleanup can match them.
    #
    # Sweeping here rather than in the `after` block is deliberate: the next probe
    # is the first moment we know the previous one is over.
    _ = sweep_stale_probes(config)

    with {:ok, guarded} <- probe_egress(config, "cc-netpol-probe-" <> suffix, policy?: true) do
      classify_guarded(config, suffix, guarded)
    end
  end

  # Only objects older than this are swept. A probe takes seconds, so anything
  # this old is abandoned — and the floor is what keeps one node's sweep from
  # deleting another node's probe out from under it while it is reading phases.
  @probe_stale_ms 300_000

  defp sweep_stale_probes(config) do
    case API.list_all(config, nil, label_selectors: [{"crowd_control.probe_sweep", "true"}]) do
      {:ok, pods} ->
        for pod <- pods,
            name = get_in(pod, ["metadata", "name"]),
            is_binary(name),
            stale_probe?(pod) do
          Logger.info("Kubernetes: sweeping abandoned network probe #{name}")
          _ = API.delete_pod(config, name)
          _ = API.delete_network_policy(config, name)
        end

        :ok

      # Fail open. A sweep that cannot list says nothing about the cluster, and
      # refusing to probe because housekeeping failed would turn a cleanup
      # problem into a provisioning outage.
      {:error, _reason} ->
        :ok
    end
  end

  defp stale_probe?(pod) do
    case Sandbox.parse_age(get_in(pod, ["metadata", "labels", "crowd_control.created_at"])) do
      nil -> false
      age -> age >= @probe_stale_ms
    end
  end

  defp classify_guarded(config, suffix, guarded) do
    if needs_control?(guarded) do
      case probe_egress(config, "cc-netpol-ctl-" <> suffix, policy?: false) do
        {:ok, control} -> probe_verdict(guarded, control)
        {:error, reason} -> {:error, reason}
      end
    else
      probe_verdict(guarded, nil)
    end
  end

  # A guarded run that is conclusive on its own does not spend a second Pod: the
  # fetch either went through (nothing is enforcing) or the container never ran
  # (the result says nothing about the network either way).
  defp needs_control?(%{phase: "Succeeded"}), do: false
  defp needs_control?(%{ran?: false}), do: false
  defp needs_control?(_guarded), do: true

  @doc false
  # The probe's entire decision, separated from the two Pod runs so that all four
  # outcomes are assertable without a cluster — a watch stream cannot be stubbed
  # through the `:req_adapter` seam, which is why this used to be live-only and
  # therefore effectively untested.
  #
  # `nil` control means one was not needed.
  @spec probe_verdict(map(), map() | nil) :: {:ok, boolean()} | {:error, term()}
  def probe_verdict(%{phase: "Succeeded"}, _control), do: {:ok, false}

  def probe_verdict(%{ran?: false}, _control) do
    {:error, {:k8s, {:network_probe_inconclusive, :probe_never_ran}}}
  end

  # Blocked, and the identical fetch succeeded without the policy. This is the
  # only path that reports enforcement.
  def probe_verdict(_guarded, %{phase: "Succeeded"}), do: {:ok, true}

  def probe_verdict(_guarded, _control) do
    {:error, {:k8s, {:network_probe_inconclusive, :control_failed}}}
  end

  defp probe_egress(config, name, opts) do
    namespace = API.namespace(config)
    pod = probe_manifest(name, namespace, config)

    with :ok <- maybe_create_probe_policy(config, name, namespace, opts[:policy?]) do
      try do
        with {:ok, _} <- API.create_pod(config, pod) do
          run_probe_pod(config, name)
        end
      after
        if opts[:policy?], do: API.delete_network_policy(config, name)
      end
    end
  end

  defp run_probe_pod(config, name) do
    with {:ok, phase} <- await_probe_phase(config, name) do
      {:ok, %{phase: phase, ran?: probe_ran?(config, name)}}
    end
  after
    _ = API.delete_pod(config, name)
  end

  # Did the container get far enough to exit on its own? A `terminated` state
  # means it ran; `waiting` means it never did.
  defp probe_ran?(config, name) do
    case API.get_pod(config, name) do
      {:ok, pod} ->
        pod
        |> get_in(["status", "containerStatuses"])
        |> List.wrap()
        |> Enum.any?(&get_in(&1, ["state", "terminated"]))

      {:error, _reason} ->
        false
    end
  end

  defp maybe_create_probe_policy(_config, _name, _namespace, false), do: :ok

  defp maybe_create_probe_policy(config, name, namespace, true) do
    case API.create_network_policy(config, probe_policy_manifest(name, namespace)) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp await_probe_phase(config, name) do
    timeout = Sandbox.provision_timeout(config)

    task =
      Task.async(fn ->
        API.wait_until(config, name, &probe_settled?/1, timeout)
      end)

    case Task.yield(task, timeout + 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, _} ->
        case API.get_pod(config, name) do
          {:ok, pod} when is_map_key(pod, "status") ->
            probe_phase(Status.phase(pod))

          {:ok, _} ->
            {:error, {:k8s, {:network_probe_failed, :no_status}}}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, {:k8s, {:network_probe_failed, :timeout}}}
    end
  end

  defp probe_phase(phase) when phase in ["Succeeded", "Failed"], do: {:ok, phase}
  defp probe_phase(other), do: {:error, {:k8s, {:network_probe_failed, other}}}

  defp probe_settled?(:deleted), do: true

  defp probe_settled?(pod) do
    Status.phase(pod) in ["Succeeded", "Failed"] or
      Status.fatal_waiting?(Status.waiting_reason(pod))
  end

  defp probe_policy_manifest(name, namespace) do
    %{
      "apiVersion" => "networking.k8s.io/v1",
      "kind" => "NetworkPolicy",
      "metadata" => %{"name" => name, "namespace" => namespace},
      "spec" => %{
        "podSelector" => %{"matchLabels" => %{"crowd_control.probe" => name}},
        "policyTypes" => ["Ingress", "Egress"]
      }
    }
  end

  @doc false
  # Public so the probe's labels and its egress command are assertable without a
  # cluster: the probe creates Pods and then waits on a watch stream, and a watch
  # cannot be stubbed through the `:req_adapter` seam.
  @spec probe_manifest(String.t(), String.t(), keyword()) :: map()
  def probe_manifest(name, namespace, config) do
    %{
      "apiVersion" => "v1",
      "kind" => "Pod",
      "metadata" => %{
        "name" => name,
        "namespace" => namespace,
        # Two labels, two jobs. The name-valued one is what this probe's own
        # NetworkPolicy selects, so it must stay unique per probe. The constant
        # one is what `sweep_stale_probes/1` selects on, since a selector cannot
        # ask for "any value"; `created_at` is what tells the sweep whether a
        # probe is abandoned or merely someone else's, in flight right now.
        "labels" => %{
          "crowd_control.probe" => name,
          "crowd_control.probe_sweep" => "true",
          "crowd_control.created_at" => to_string(System.system_time(:millisecond))
        }
      },
      "spec" => %{
        "restartPolicy" => "Never",
        "automountServiceAccountToken" => false,
        "enableServiceLinks" => false,
        "containers" => [
          %{
            "name" => "probe",
            "image" => config[:network_probe_image] || @default_probe_image,
            "command" => ["/bin/sh", "-c", probe_script(config)],
            "securityContext" => %{
              "allowPrivilegeEscalation" => false,
              "capabilities" => %{"drop" => ["ALL"]}
            }
          }
        ]
      }
    }
  end

  # A TCP connect to the API server, and deliberately nothing more ambitious.
  #
  # The probe used to `wget http://1.1.1.1`, which made a *security* decision
  # depend on the internet: a slow link or a dropped packet inside the 5s window
  # failed the guarded run, and a failed guarded run reads as "policy stopped
  # it". That direction of error is the dangerous one, and it was observed —
  # this reported enforcement on a cluster with no policy controller at all.
  #
  # The API server's ClusterIP is reachable from every Pod on a working cluster
  # by construction, and `KUBERNETES_SERVICE_HOST` is injected by the kubelet
  # even with `enableServiceLinks: false` (verified). So: no DNS, no TLS, no
  # internet, no name resolution — one TCP handshake, which is exactly what a
  # deny-all egress policy blocks and nothing else plausibly does.
  #
  # `:network_probe_url` remains for callers who specifically want to prove
  # *internet* egress is blocked. It is the less deterministic choice and the
  # control run is what keeps it honest.
  defp probe_script(config) do
    case config[:network_probe_url] do
      nil ->
        ~S|nc -z -w 5 "$KUBERNETES_SERVICE_HOST" "${KUBERNETES_SERVICE_PORT:-443}"|

      url ->
        "wget -q -O- -T 5 #{Shell.escape(url)} >/dev/null 2>&1"
    end
  end
end
