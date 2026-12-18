defmodule CrowdControl.Backend.Kubernetes.Pod do
  @moduledoc false

  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.Drain
  alias CrowdControl.Backend.Kubernetes.Sandbox
  alias CrowdControl.Backend.Kubernetes.Services
  alias CrowdControl.Backend.Shell

  @container "cc"
  @init_container "cc-init"

  # Only used when :readonly_rootfs is enabled: the FIFO and tee directories are
  # emptyDir volumes either way (the init container has to hand the FIFO across),
  # and this is what turns them into in-memory ones. `medium: Memory` keeps them
  # off the node's disk. Unlike Docker's Tmpfs there is NO way to ask for
  # noexec/nosuid here -- see the Kubernetes moduledoc.
  @default_volume_sizes %{
    "/tmp" => "64Mi",
    "/var/run" => "8Mi",
    "/var/log" => "64Mi",
    "/var/log/cc" => "64Mi"
  }

  def container_name, do: @container

  def validate_volumes(handle) do
    case CrowdControl.Volume.normalize(handle.config, mount_paths(handle) ++ [handle.env_path]) do
      {:ok, _mounts} -> :ok
      {:error, reason} -> {:error, {:k8s, reason}}
    end
  end

  @doc false
  # What `Services`' manifests need from a handle. Exported so the manifests
  # are assertable through the same context provisioning builds.
  @spec service_context(Kubernetes.t()) :: Services.ctx()
  def service_context(%Kubernetes{} = handle) do
    capture_dir = Path.dirname(handle.tee_path)

    %{
      session_key: handle.session_key,
      owner: handle.owner,
      namespace: handle.namespace,
      config: handle.config,
      capture_dir: capture_dir,
      capture_volume: volume_name(capture_dir),
      sweep_after_ms: Map.get(handle, :sweep_after_ms)
    }
  end

  # --- manifest ---

  @doc false
  # Exported so the entire hardening surface is assertable with no cluster.
  # This is the most important test seam in the backend: every row of the
  # Docker-parity table, plus the two k8s-only requirements, is a pure property
  # of this map. See kubernetes_unit_test.exs.
  @spec pod_manifest(Kubernetes.t()) :: map()
  def pod_manifest(%Kubernetes{} = handle), do: pod_manifest(handle, [], %{})

  @doc false
  # The same, for a session with `:services` (normalized, from
  # `Services.normalize/2`) and the ClusterIPs `create_services/3` read back.
  @spec pod_manifest(Kubernetes.t(), [CrowdControl.Service.t()], %{String.t() => String.t()}) ::
          map()
  def pod_manifest(%Kubernetes{} = handle, services, ips) do
    config = handle.config
    ctx = service_context(handle)
    in_pod = Services.in_pod(services)

    %{
      "apiVersion" => "v1",
      "kind" => "Pod",
      "metadata" => %{
        "name" => handle.pod_name,
        "namespace" => handle.namespace,
        # `role` is what keeps `list_live/1` from mistaking a service Pod —
        # which carries the same session and owner labels — for a sandbox.
        "labels" => %{
          "crowd_control.session" => handle.session_key,
          "crowd_control.owner_hash" => Sandbox.owner_label(handle.owner),
          "crowd_control.created_at" => to_string(System.system_time(:millisecond)),
          "crowd_control.role" => "sandbox"
        },
        # Annotation VALUES are unconstrained, so the raw owner lives here and
        # Reaper.owned_by?/3 keeps comparing exact strings. The KEY has no "/"
        # for the same reason the label keys do not: a key with a "/" has its
        # prefix must be a lowercase DNS subdomain and "_" is illegal in one.
        #
        # The three paths are here because a rebuilt handle otherwise loses them.
        # `list_live/1` reconstructs handles from the Pod, and it used to take the
        # paths from the *caller's* opts — so a session provisioned with a custom
        # `:tee_path` resumed against the default path after a reattach, reading a
        # file that does not exist, with a byte offset that referred to another
        # file entirely. The paths are provisioning facts about this sandbox, so
        # they belong on the object rather than in whichever process asks about it.
        #
        # `services` and `sandbox_ports` are here for the same reason: they are
        # what `destroy/1` derives every other object's name from, and a handle
        # rebuilt by `list_live/1` has nothing else to go on.
        "annotations" =>
          handle
          |> Sandbox.object_annotations()
          |> Map.merge(%{
            "crowd_control.tee_path" => handle.tee_path,
            "crowd_control.fifo_path" => handle.fifo_path,
            "crowd_control.env_path" => handle.env_path
          })
          |> maybe_put("crowd_control.services", Services.encode_refs(Services.refs(services)))
          |> maybe_put("crowd_control.sandbox_ports", Sandbox.encode_ports(handle.sandbox_ports))
      },
      "spec" =>
        %{
          # Non-negotiable. A restarted container truncates the tee file and
          # invalidates every persisted byte_offset. Making restart impossible
          # is cheaper and safer than trying to detect it.
          "restartPolicy" => "Never",

          # Not options, and the reason they are not is in the Kubernetes moduledoc: a
          # projected SA token hands untrusted model-driven code a live cluster
          # credential, and service links map the cluster into its env.
          "automountServiceAccountToken" => false,
          "enableServiceLinks" => false,
          "initContainers" => [init_container_spec(handle) | Services.sidecars(ctx, in_pod)],
          "containers" => [container_spec(handle)],
          "volumes" => volumes(handle) ++ Services.sidecar_volumes(ctx, in_pod)
        }
        # No DNS: every peer the sandbox may reach is pinned to its ClusterIP.
        |> maybe_put("hostAliases", presence(Services.host_aliases(:sandbox, services, ips)))
        |> maybe_put("terminationGracePeriodSeconds", Drain.termination_grace_period(in_pod))
        |> put_pod_security_context(config)
        |> put_scheduling(config)
    }
  end

  # The FIFO is created here, in a container that does nothing else, and NOT in
  # the sandbox.
  #
  # `mkfifo` issues `mknod(2)`, which the container runtime's seccomp profile
  # gates on CAP_MKNOD. Verified on containerd/OrbStack: `capabilities.drop:
  # ["ALL"]` alone still lets it through, and `allowPrivilegeEscalation: false`
  # alone does too, but **together** they take CAP_MKNOD out of the effective
  # set and `mkfifo` fails with ENOENT -- an error message that points at the
  # directory rather than the capability, which is exactly how this costs an
  # afternoon.
  #
  # Handing the sandbox `cap_add: ["MKNOD"]` would fix it in one line and is
  # what Docker's own default capability set does. It is still the wrong trade
  # here: the sandbox runs untrusted model-driven code for hours, and the
  # capability is needed for a single syscall at startup. An init container
  # holds it for milliseconds, exits, and leaves the FIFO on a shared volume.
  defp init_container_spec(handle) do
    %{
      "name" => @init_container,
      "image" => handle.image,
      "command" => ["/bin/sh", "-c", init_script(handle)],
      "securityContext" => %{
        "allowPrivilegeEscalation" => false,
        "capabilities" => %{"drop" => ["ALL"], "add" => ["MKNOD"]}
      },
      "volumeMounts" => volume_mounts(handle)
    }
  end

  defp container_spec(handle) do
    config = handle.config

    %{
      "name" => @container,
      "image" => handle.image,
      # PID 1 holds the Pod open until the CLI is done, then exits with the CLI's
      # status. It is deliberately not the CLI itself: the tee file has to
      # outlive any individual exec, and the CLI is started later by a detaching
      # exec that reparents to this process.
      #
      # It used to be `sleep infinity`, which made a dead CLI invisible. The CLI
      # is a grandchild after `setsid`, so when it died the container stayed
      # Running, `tail -f` never ended, no `:eof` was ever cast, and the session
      # waited forever while the Pod kept billing. Waiting on the status file
      # turns that into a terminal Pod phase, which every existing mechanism —
      # the reader's liveness check, `await_exit/2`, the reaper — already
      # understands.
      "command" => ["/bin/sh", "-c", supervise_script(handle)],
      "securityContext" =>
        %{
          # Hardening defaults, on by default for the same reason Docker's are:
          # the code running in here is model-driven and untrusted, and neither
          # breaks an ordinary CLI. Note there is no PidsLimit equivalent to set
          # alongside them -- see the Kubernetes moduledoc.
          "allowPrivilegeEscalation" => Keyword.get(config, :allow_privilege_escalation, false),
          "capabilities" => %{"drop" => config[:cap_drop] || ["ALL"]}
        }
        |> maybe_put("readOnlyRootFilesystem", !!config[:readonly_rootfs] || nil)
        |> put_run_as(config),
      "volumeMounts" => volume_mounts(handle)
    }
    |> maybe_put("resources", resources(config))
  end

  defp init_script(handle) do
    "mkfifo -m 600 #{Shell.escape(handle.fifo_path)} && " <>
      "mkdir -p #{Shell.escape(Path.dirname(handle.tee_path))}"
  end

  # PID 1: block until the launcher reports the CLI's status, then adopt it.
  #
  # A 1s poll rather than a blocking read on a second FIFO, because the FIFO
  # would have to be created by the init container and the poll costs nothing on
  # a path that is idle by definition. Container exit is not the latency-
  # sensitive event: the reader learns the CLI is gone the moment `tail -f` dies
  # with the container, not from the Pod phase.
  #
  # The second clause is what makes this robust rather than merely usual. The
  # status file is written by the launcher, so anything that kills the launcher
  # *before* it reports — an OOM kill of the whole process group, a `kill -9` on
  # the pipeline, a node under memory pressure — leaves a status that will never
  # arrive. Waiting on it forever would reintroduce exactly the hang this fix
  # exists to remove, one level up. So PID 1 also watches the launcher itself and
  # treats its disappearance as an abnormal end.
  #
  # Order matters: status is checked first, and the launcher writes the status
  # before exiting, so a normal end is never misread as a vanished launcher.
  #
  # `/proc/<pid>` rather than `kill -0`: it needs no signal permission and no
  # opinion about which builtins this image's `sh` shipped with.
  #
  # The status is validated before `exit` because a non-numeric argument makes
  # `sh` fail in a way that reports the wrong thing — an unreadable status means
  # "something went wrong", i.e. 1.
  #
  # The TERM trap is what makes a delete grace period short. PID 1 gets the
  # kubelet's SIGTERM and nothing else does, so without it the CLI runs on
  # until the SIGKILL at the end of the grace — the whole drain budget, during
  # which `destroy/1` holds the Pod's NetworkPolicy and waits. The launcher is
  # a `setsid` session leader, so its pid is the pipeline's process group, and
  # `kill -TERM -<pgid>` (dash and busybox both take it; `kill --` they do
  # not) reaches the CLI and `tee` at once. The loop then sees the launcher
  # gone and exits. With no launcher yet there is nothing to forward to, and
  # PID 1 exits as a shell killed by TERM would.
  defp supervise_script(handle) do
    status = Shell.escape(status_path(handle))
    pid = Shell.escape(launcher_pid_path(handle))

    "forward() { p=$(cat #{pid} 2>/dev/null); " <>
      ~s|if [ -n "$p" ]; then kill -TERM -"$p" 2>/dev/null; else exit 143; fi; }; | <>
      "trap forward TERM; " <>
      "while [ ! -e #{status} ]; do " <>
      "if [ -e #{pid} ] && [ ! -d \"/proc/$(cat #{pid} 2>/dev/null)\" ]; then " <>
      "echo 1 > #{status}; break; fi; " <>
      "sleep 1; done; " <>
      "code=$(cat #{status} 2>/dev/null); " <>
      "case \"$code\" in ''|*[!0-9]*) code=1;; esac; " <>
      "exit \"$code\""
  end

  # Both live beside the FIFO, so they are inside a directory that is already an
  # emptyDir mount and already writable under :readonly_rootfs. Deriving them
  # rather than adding options keeps the handle's path set unchanged, which
  # matters because those paths are what a persisted offset refers to.
  def status_path(handle), do: Path.join(Path.dirname(handle.fifo_path), "cc.status")
  def launcher_pid_path(handle), do: Path.join(Path.dirname(handle.fifo_path), "cc.launcher")

  defp resources(config) do
    limits =
      %{}
      |> maybe_put("memory", config[:memory] && to_string(config[:memory]))
      |> maybe_put("cpu", config[:cpus] && "#{trunc(config[:cpus] * 1000)}m")

    if map_size(limits) == 0, do: nil, else: %{"limits" => limits}
  end

  # The FIFO and tee directories are volumes unconditionally, because the init
  # container has to hand the FIFO across to the sandbox and a container's own
  # writable layer is not shared. That also makes `:readonly_rootfs` a pure
  # toggle: the two paths the design depends on are already writable, so the
  # only thing left to decide is whether everything *else* is.
  defp mount_paths(handle) do
    [Path.dirname(handle.fifo_path), Path.dirname(handle.tee_path)]
    |> then(&if handle.config[:readonly_rootfs], do: &1 ++ ["/tmp"], else: &1)
    |> Enum.uniq()
  end

  defp volume_mounts(handle) do
    transport =
      for path <- mount_paths(handle), do: %{"name" => volume_name(path), "mountPath" => path}

    user =
      for {mount, i} <- Enum.with_index(user_volumes(handle)) do
        %{
          "name" => user_volume_name(i),
          "mountPath" => mount.target,
          "readOnly" => mount.read_only
        }
      end

    transport ++ user
  end

  # Disk-backed and unbounded by default, so the tee file is no more capped than
  # it would be on the container filesystem -- `:max_stream_bytes` is the cap
  # that exists on purpose. Under `:readonly_rootfs` they become in-memory, and
  # then a size limit is mandatory: an unbounded `medium: Memory` emptyDir is
  # charged against the node and will evict the Pod rather than fail the write.
  defp volumes(handle) do
    sizes = handle.config[:volume_sizes] || @default_volume_sizes

    transport =
      for path <- mount_paths(handle) do
        body =
          if handle.config[:readonly_rootfs] do
            %{"medium" => "Memory", "sizeLimit" => sizes[path] || "64Mi"}
          else
            %{}
          end

        %{"name" => volume_name(path), "emptyDir" => body}
      end

    transport ++ user_volume_specs(handle)
  end

  # `:name` is a PersistentVolumeClaim and `:host_path` is a hostPath, which are
  # the two things a Kubernetes Pod can mount without this library provisioning
  # storage on the caller's behalf. The claim must already exist and be bound:
  # creating one needs `persistentvolumeclaims` RBAC and leaves an object behind
  # that outlives the sandbox, which is a lifecycle this backend does not own.
  defp user_volume_specs(handle) do
    for {mount, i} <- Enum.with_index(user_volumes(handle)) do
      body =
        case mount.kind do
          :volume -> %{"persistentVolumeClaim" => %{"claimName" => mount.source}}
          :host_path -> %{"hostPath" => %{"path" => mount.source}}
        end

      Map.put(body, "name", user_volume_name(i))
    end
  end

  defp user_volumes(handle) do
    CrowdControl.Volume.normalize!(handle.config, mount_paths(handle) ++ [handle.env_path])
  end

  # Indexed rather than derived from the source: a PVC name may be up to 253
  # characters and a volume name must be a 63-character RFC 1123 label, so
  # deriving one would need truncation, and truncation collides. The mountPath
  # in the same manifest is what identifies it to a reader.
  defp user_volume_name(index), do: "cc-vol-#{index}"

  defp volume_name("/" <> rest), do: "cc-" <> String.replace(rest, "/", "-")

  defp put_run_as(security_context, config) do
    case {config[:run_as_user], config[:run_as_group]} do
      {nil, nil} ->
        security_context

      {user, group} ->
        security_context
        |> maybe_put("runAsUser", user)
        |> maybe_put("runAsGroup", group)
        |> Map.put("runAsNonRoot", user != 0)
    end
  end

  defp put_pod_security_context(spec, config) do
    if config[:run_as_user] do
      # Also at Pod level so the emptyDir volumes are group-writable by the
      # non-root user; a container-level runAsUser alone leaves them root-owned.
      Map.put(spec, "securityContext", %{
        "fsGroup" => config[:run_as_group] || config[:run_as_user]
      })
    else
      spec
    end
  end

  # --- sandbox runtime and placement ---

  # `runtimeClassName` selects a container runtime handler -- gVisor's `runsc`,
  # Kata Containers -- in place of the node's default `runc`. It is the one
  # option in this backend that changes the kernel boundary rather than what a
  # container may ask of the host kernel it already shares: capability drops,
  # `allowPrivilegeEscalation: false` and a missing service-account token all
  # narrow requests to a *shared* kernel, and a container escape defeats them
  # together. A sandbox runtime answers those syscalls somewhere else.
  #
  # Never defaulted. The RuntimeClass admission controller rejects a Pod naming
  # a RuntimeClass that does not exist, so guessing `"gvisor"` would convert
  # every working cluster without it into a provisioning failure.
  #
  # `:node_selector` and `:tolerations` ride along because a RuntimeClass alone
  # usually is not enough: sandbox node pools are tainted (GKE Sandbox uses
  # `sandbox.gke.io/runtime=gvisor:NoSchedule`), and a Pod that cannot tolerate
  # the taint stays Pending until `:provision_timeout` -- a slow, opaque failure
  # for something a caller can state in one line.
  defp put_scheduling(spec, config) do
    spec
    |> maybe_put("runtimeClassName", config[:runtime_class])
    |> maybe_put("nodeSelector", config[:node_selector])
    |> maybe_put("tolerations", config[:tolerations])
  end

  # Shape-checked here rather than at the API server, because these three land
  # in a Pod spec that is only submitted after a NetworkPolicy may already have
  # been created. A 422 at that point costs a rollback; a typo is worth
  # catching before anything exists.
  @doc false
  @spec validate_runtime!(keyword()) :: :ok | {:error, term()}
  def validate_runtime!(config) do
    with :ok <- validate_runtime_class(config[:runtime_class]),
         :ok <- validate_node_selector(config[:node_selector]) do
      validate_tolerations(config[:tolerations])
    end
  end

  defp validate_runtime_class(nil), do: :ok
  defp validate_runtime_class(name) when is_binary(name) and name != "", do: :ok
  defp validate_runtime_class(other), do: {:error, {:k8s, {:invalid_runtime_class, other}}}

  defp validate_node_selector(nil), do: :ok

  defp validate_node_selector(map) when is_map(map) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end) do
      :ok
    else
      {:error, {:k8s, {:invalid_node_selector, map}}}
    end
  end

  defp validate_node_selector(other), do: {:error, {:k8s, {:invalid_node_selector, other}}}

  defp validate_tolerations(nil), do: :ok

  defp validate_tolerations(list) when is_list(list) do
    if Enum.all?(list, &is_map/1) do
      :ok
    else
      {:error, {:k8s, {:invalid_tolerations, list}}}
    end
  end

  defp validate_tolerations(other), do: {:error, {:k8s, {:invalid_tolerations, other}}}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp presence([]), do: nil
  defp presence(list), do: list
end
