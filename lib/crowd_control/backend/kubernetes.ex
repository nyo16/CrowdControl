defmodule CrowdControl.Backend.Kubernetes do
  @moduledoc """
  Runs the CLI inside a Kubernetes Pod over the API server.

  Requires the optional `:kubereq` dependency:

      {:kubereq, "~> 0.4.4"}

  Session-facing semantics are indistinguishable from `CrowdControl.Backend.Docker`:
  the same FIFO/tee I/O architecture, the same byte-exact resume, the same
  reader contract, `reattachable?/0 == true`. What differs is everything about
  *how*, and three of those differences are load-bearing enough to state up
  front.

  ## How I/O works

      provision  POST   /api/v1/namespaces/{ns}/pods
                 initContainer: mkfifo -m 600 <fifo> && mkdir -p <teedir>
                 container:     wait for <status>, then exit with it

      exec       POST   /api/v1/namespaces/{ns}/pods/{pod}/exec   (stdin)
                 sh -c 'umask 077; cat > <env>'      <- the secrets channel
                 then a second, detaching exec:
                 setsid sh -c 'echo $$ > <launcher>; . <env>; rm -f <env>;
                               exec 3<> <fifo>;
                               { <cli> <&3; echo $? > <status>.partial; }
                                 | tee <tee>;
                               mv -f <status>.partial <status>' \
                           </dev/null >/dev/null 2>&1 &

      write      POST   .../exec   sh -c 'head -c <n> >> <fifo>'
                 frame bytes on the stdin channel, never in argv

      read       POST   .../exec   tail -c +<byte_offset + 1> -f <tee>
                 over a long-lived `Kubereq.PodExec` websocket

      destroy    DELETE /api/v1/namespaces/{ns}/pods/{pod}?gracePeriodSeconds=0
                 (the drain budget instead when a :pod sidecar is drained,
                 and then GET until the Pod is gone, so its NetworkPolicy
                 outlives it), with every :separate Pod off `sbx`; then the
                 :separate Pods on `sbx`, and every other object the
                 session's :services derived

  Three details are load-bearing and were all established empirically, exactly as
  under Docker:

    * **The FIFO is held open read-write** (`exec 3<> <fifo>`). A plain
      `< <fifo>` redirect sees EOF the moment the first writer detaches, which
      collapses the pipeline and kills the CLI — so the second prompt of every
      session would be lost.
    * **`tail -c +N` is 1-indexed**, hence `byte_offset + 1`. Off by one here
      duplicates a byte per resume, which corrupts the JSON line stream.
    * **PID 1 relays the CLI's exit status**, and is not the CLI itself. The
      container's process cannot *be* the CLI, because the tee file has to outlive
      any individual exec and the CLI is started later by a detaching one. But it
      must still notice the CLI: `setsid` makes the CLI a grandchild, so while PID
      1 was `sleep infinity` a crashed CLI left the container `Running`, `tail -f`
      never ended, no `:eof` was ever cast, and the session waited forever while
      the Pod billed forever. The launcher writes the CLI's own status after `tee`
      drains — never before, or PID 1 could exit while bytes were still buffered —
      and PID 1 adopts it. A launcher killed before it can report is detected
      through its pid file and reported as exit 1, because that hang is the same
      bug one level up.

  ## Secrets travel the exec stdin channel, never argv and never the API object

  The Kubernetes exec API **has no `env` parameter** — `pods/exec` has no such
  field and `kubectl exec` has no `--env`. Docker's first-class `Env` array,
  which is what keeps provider keys out of the sandbox's own `ps` there, simply
  does not exist here. The two obvious replacements are both worse than the
  problem:

    * `env` in the Pod spec puts the key in the Pod object, i.e. in etcd,
      readable by anyone with `get pods` and printed by `kubectl describe`. That
      trades an in-sandbox `ps` leak for a cluster-wide one.
    * A `Secret` plus `envFrom` has the same etcd residency, plus `secrets`
      RBAC, plus a second object left behind on a crash.

  So the env arrives as a file written over the exec **stdin** channel
  (websocket channel 0) at `umask 077`, and the launch command sources *and
  unlinks* it before the CLI starts. The bytes never enter argv, never enter the
  API object, and the file is gone by the time the sandbox can read anything.
  Values are quoted with `CrowdControl.Backend.Shell.escape/1`.

  That is the CLI's env, which a session supplies per `exec/4`. A sidecar
  service's `env` is fixed at provision and read by a container this backend
  never execs into, so it takes the per-session Secret route instead (see
  "Services" below): out of the Pod spec, at the cost of the `secrets` RBAC.

  ## Live and resume are the same code path

  `start_reader/3` is `reattach/2` at offset 0, as under Docker. One addition:
  because `tail -f` never ends while the Pod lives, a websocket close frame
  means the *channel* dropped, not the stream — so the reader **reconnects at
  `byte_offset`** instead of casting `:eof`. Resume is free by construction, so
  a transport blip costs nothing. `:eof` is cast only once the Pod is confirmed
  not `Running`, or after five consecutive fruitless reconnects.

  ## Two hardening regressions versus Docker

  Both are stated rather than silently dropped, and both are in `SECURITY.md`:

    * **No `PidsLimit` equivalent.** Docker sets a 512-PID fork-bomb ceiling
      deliberately and separately from `Memory`. There is no Pod-spec field for
      it; `podPidsLimit` is node-level kubelet configuration. A fork bomb in
      model output is unbounded unless the cluster operator sets it.
    * **No `noexec,nosuid` on the writable mounts.** Docker's `Tmpfs` takes
      mount flags; `emptyDir` mounts `rw,relatime` with no flag control, so
      `/tmp` can stage and execute a binary even under
      `readOnlyRootFilesystem: true`.

  Against that, two hardening requirements exist here that Docker has no
  analogue for, and they are **not options**:

    * `automountServiceAccountToken: false` — a default Pod is handed a
      projected API credential and a reachable API server. That is a live
      cluster credential sitting on disk inside a sandbox running untrusted
      model-driven code.
    * `enableServiceLinks: false` — otherwise every Service's host and port is
      injected into the sandbox's environment: free cluster reconnaissance.

  ## Network posture is never inferred

  Unlike Docker, where `:network_mode` defaults to `"none"` and a Pod therefore
  starts with no network at all, a Kubernetes Pod always has cluster networking.
  There is no "none". `:network` is therefore explicit:

    * `:deny_all` — this backend creates a deny-all `Ingress`+`Egress`
      NetworkPolicy selecting the Pod, before the Pod exists, and deletes it
      with the Pod.
    * `{:policy, name}` — assert a policy the caller manages. It is fetched and
      provisioning fails if it is absent, rather than trusting the claim.
    * `:unrestricted` — the Pod can reach the cluster and the internet.

  Omitting `:network` **and** setting `:proxy_url` or `:api_url` is refused with
  `{:error, {:k8s, :network_policy_required}}`, for the same reason Docker
  refuses to infer `bridge`.

  A declaration is not enforcement. NetworkPolicy objects are accepted by any
  API server, but only enforced by a CNI with a policy controller, and not
  necessarily on every path — OrbStack's enforces pod-to-pod and internet
  policy, yet a deny-all Pod still reaches the API server. So `:deny_all` runs a
  one-time per-cluster enforcement probe (a throwaway Pod under a deny-all
  policy attempting egress) and refuses to start on
  `{:error, {:k8s, :network_policy_not_enforced}}`. Reporting a boundary that
  does not exist is worse than refusing to start.

  ## Options

    * `:image` — Pod image (required). Needs the CLI plus `sh`, `tail`, `tee` and
      `head` on `PATH`; busybox and coreutils both suffice. `head -c` is what
      bounds the credential read and every `write/2` — see `API.exec_stdin/5`
      for why stdin EOF cannot be used for that
    * `:namespace` — default: the kubeconfig context's namespace, else `"default"`
    * `:kubeconfig` — a `%Kubereq.Kubeconfig{}`, a pipeline module, or
      `{module, opts}`; default `Kubereq.Kubeconfig.Default`, which covers both
      a developer's `~/.kube/config` and an in-cluster ServiceAccount
    * `:network` — `:deny_all` | `{:policy, name}` | `:unrestricted`; see above
    * `:network_probe` — `false` skips the `:deny_all` enforcement probe for
      callers who already know their CNI enforces
    * `:network_probe_image` — probe image, default `"busybox:1.36"`
    * `:network_probe_url` — probe *internet* egress instead of the default,
      which is a TCP connect to the API server's ClusterIP. The default needs no
      DNS and no internet, so it does not make a security decision depend on
      external reachability; set this only if internet egress is what you need
      proven blocked
    * `:cpus` — fractional CPU limit, e.g. `1.5`
    * `:memory` — byte limit, e.g. `512 * 1024 * 1024`
    * `:tee_path` — default `/var/log/cc/out.jsonl`
    * `:fifo_path` — default `/var/run/cc.fifo`
    * `:env_path` — default `/var/run/cc.env`
    * `:volumes` — mounts, `[%{name: "ws-claim", target: "/workspace"}]`. One
      shape across every substrate; see `CrowdControl.Volume`. Here a `:name`
      is a **PersistentVolumeClaim** that must already exist and be bound, and
      a `:host_path` is a `hostPath`. Neither is created for you: provisioning
      storage needs RBAC that running sandboxes does not justify
    * `:timeout` — HTTP receive timeout, default 30s
    * `:exec_timeout` — wall-clock bound on every short exec, default 15s
    * `:provision_timeout` — wall-clock bound on reaching `Running`, default 120s
    * `:orphan_margin_ms` — what the orphan sweep adds to `:provision_timeout`
      before a session's objects count as abandoned, default 60s; read both
      when provisioning (the `crowd_control.sweep_after_ms` stamp) and by
      `sweep_orphans/1`. Mainly for tests, which cannot wait out a minute
    * `:destroy_margin_ms` — how long past a drained Pod's grace `destroy/1`
      waits to see it gone before keeping its NetworkPolicy, default 10s.
      Mainly for tests, which cannot wait out a Pod that never goes
    * `:pod_poll_ms` — reader's idle Pod-liveness poll, default 60s
    * `:max_inflight_bytes` — reader backpressure watermark, default 4 MiB
    * `:proxy_url`, `:session_token` — see the egress proxy contract in
      `SECURITY.md`
    * `:runtime_class` — `runtimeClassName`, e.g. `"gvisor"` or `"kata"`. This
      is the Kubernetes-level sandboxing control and the only option here that
      changes *which kernel* the container talks to; see "Sandbox runtimes"
      below
    * `:node_selector` — map of node labels, e.g.
      `%{"sandbox.gke.io/runtime" => "gvisor"}`
    * `:tolerations` — list of raw toleration maps, needed to schedule onto the
      tainted node pools sandbox runtimes usually run on
    * `:services` — sidecars, each a `CrowdControl.Service` spec with a
      required `placement`; see "Services" below
    * `:sandbox_ports` — the sandbox's own app ports that a `:separate`
      service sharing `sbx` may reach as `sandbox:<port>` (a dev server under
      test, from a browser). Creates a ClusterIP Service for the alias

  Hardening:

    * `:cap_drop` — default `["ALL"]`
    * `:allow_privilege_escalation` — default `false`
    * `:run_as_user` / `:run_as_group` — opt-in; sets `runAsNonRoot` too
    * `:readonly_rootfs` — default `false`. The FIFO and tee directories
      (`Path.dirname/1` of `:fifo_path` and `:tee_path`, so `/var/run` and
      `/var/log/cc` by default) are `emptyDir` volumes either way, because the
      init container has to hand the FIFO across to the sandbox. Turning this on
      makes them `medium: Memory` with a size limit, adds `/tmp`, and sets
      `readOnlyRootFilesystem` on the sandbox container.
    * `:volume_sizes` — per-mount-path size limits, applied under
      `:readonly_rootfs`; default 64Mi, 8Mi for `/var/run`

  `:cap_drop`, `:allow_privilege_escalation` and `:readonly_rootfs` are also
  every service container's default, overridable per service exactly as on
  Compose (`host_config:`, weakening keys declared in `weaken:`).

  ## Services

  `:services` takes the same spec maps `CrowdControl.Provider.Compose` does —
  see `CrowdControl.Service` — plus a **required** `placement`, and
  `CrowdControl.Backend.Kubernetes.Services` has the full rules:

    * `:pod` — a native sidecar after `cc-init` in the sandbox Pod
      (Kubernetes ≥ 1.29). It shares the sandbox's network namespace, so
      `egress: :allow` is refused. A read-only mount of the capture directory
      is how a log shipper reads the transcript.
    * `:separate` — its own Pod, ClusterIP Service and NetworkPolicy, named
      `cc-<session_key>-<name>` (`name` at most 27 characters).
    * `{:external, target}` — nothing is created; peers sharing its network
      get an egress rule to the `target` selector or CIDR. One the sandbox
      reaches must be private or narrow, may not be `egress: :allow`, and
      reaches kube-dns only with `allow_dns: true` (see
      `CrowdControl.Backend.Kubernetes.Services.check_external/2`).

  NetworkPolicy edges come from `networks:` membership, as Compose networks
  do: the sandbox is on `sbx`, parties sharing a network may reach each
  other's `ports`, and an `egress: :allow` service — which may not share a
  network with the sandbox — gets TCP 443 to the internet minus every private
  range. Nothing gets kube-dns except that service: every Pod carries
  `hostAliases` mapping its peers' names to their ClusterIPs instead, so
  `browser:8931` resolves as it does on Compose. Using `:services` requires an
  explicit `:network`, and runs the enforcement probe below whenever a
  `:separate` service exists, whatever `:network` says.

  `provision/1` validates every spec and checks the version floor before its
  first create, then creates in this order: ConfigMaps (`:files`) → Secrets
  (`env`) → NetworkPolicies → Services → service Pods → wait for every
  service Pod's readiness (one `:provision_timeout` for all) → confirm
  `<pod>-deny-all` still exists (`{:k8s, {:policy_missing, name}}` if not) →
  the sandbox Pod. Any failure runs `destroy/1`, which derives every name
  from the `crowd_control.services` annotation the sandbox Pod carries and
  deletes each unconditionally, 404 being success. A crash between the first
  service object and the sandbox Pod is the one case `destroy/1` cannot
  reach; the reaper's `sweep_orphans/1` call removes those once no live
  sandbox Pod claims their session and they are past both the reaper's
  `:provision_timeout` plus `:orphan_margin_ms` and their own
  `crowd_control.sweep_after_ms` annotation (the provisioning session's
  `:provision_timeout` plus its margin, as wall-clock milliseconds). The
  sweep also deletes a finished sandbox Pod (`Succeeded` or `Failed`, and
  not already being deleted) of this owner, on the same owner and window
  checks but timed from when its last container finished, so a session
  still reading its exit code keeps the whole window: once the reaper has
  dropped a record whose `destroy/1` failed, nothing else names it again.

  A Pod with a drained sidecar is deleted with a grace period, and it keeps
  running for it. Its NetworkPolicy is what keeps it isolated, so `destroy/1`
  waits for the Pod to be gone (its grace plus 10 s) before deleting the
  policy, and the same for each drained `:separate` service and its own
  policy; the CLI gets the `SIGTERM` PID 1 receives. A Pod still there at the
  deadline keeps its policy, and the sweep, which counts a terminating Pod
  as live, removes it later. A `:separate` service on `sbx` is one the
  sandbox Pod can reach — a drained sidecar may be shipping to it — so its
  Pod is deleted only once the sandbox Pod's wait is over; every other
  `:separate` Pod is deleted with the sandbox Pod, and the waits overlap.
  `destroy/1` therefore blocks for up to whichever is longest: the sandbox's
  wait plus the longest wait of a drained service on `sbx`, or the wait of
  any drained service off `sbx`. A Pod whose DELETE fails (anything but a
  404) keeps its policy too, whatever its grace. A sandbox Pod whose DELETE
  failed and that may still be running (phase `Running` or `Unknown`, or
  unreadable) keeps its `sbx` services as well — their Pods, Services and
  NetworkPolicies, since it may still reach them — and a later `destroy/1`
  (the reaper's orphan pass) or the sweep removes them once it is gone. One
  that is finished or gone loses them as a deleted sandbox would. So does
  one still `Pending`: its in-Pod sidecars may already run, but its agent
  has not started, and deleting the services fails closed — it loses
  reachability, never posture, and its deny-all stays — while keeping them
  would leave them for good beside a Pod stuck `Pending` (an
  `ImagePullBackOff`, say), which nothing else reaps.

  A service's `env` goes in a per-session Secret, `cc-<key>-<name>-env`
  (`crowd_control.role=service-secret`), which its container reads by
  `secretKeyRef`: no literal value is in any Pod spec, a `:pod` sidecar's
  included, nor in the `crowd_control.services` annotation. The Secret is
  readable by anyone with `get secrets` in the namespace and deleted with
  the session. `:files` (a ConfigMap) is for configuration only.

  ## RBAC

  The identity this backend runs as needs, in `:namespace`:

      pods            create, get, list, delete
      pods/exec       create
      pods/log        get                       # diagnostics on a failed provision
      events          list                      # diagnostics on a failed provision
      networkpolicies create, get, list, delete # create/delete under :deny_all or
                                                # with a :separate service
      services        create, get, list, delete # :separate services, :sandbox_ports
      configmaps      create, get, list, delete # services with :files
      secrets         create, get, list, delete # services with env

  `list` on `services`, `configmaps`, `secrets` and `networkpolicies` is
  what the reaper's orphan sweep needs, so grant it wherever the reaper runs
  this backend, even before any session uses `:services`; without it the
  sweep logs a warning and deletes nothing.
  """

  @behaviour CrowdControl.Backend

  alias CrowdControl.Backend.Credentials
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Inventory
  alias CrowdControl.Backend.Kubernetes.Pod
  alias CrowdControl.Backend.Kubernetes.Policy
  alias CrowdControl.Backend.Kubernetes.Provision
  alias CrowdControl.Backend.Kubernetes.Reader
  alias CrowdControl.Backend.Kubernetes.Sandbox
  alias CrowdControl.Backend.Kubernetes.Services
  alias CrowdControl.Backend.Kubernetes.Status
  alias CrowdControl.Backend.Kubernetes.Teardown
  alias CrowdControl.Backend.Shell

  defstruct [
    :pod_name,
    :namespace,
    :cluster_id,
    :image,
    :tee_path,
    :fifo_path,
    :env_path,
    :session_key,
    :owner,
    :sweep_after_ms,
    services: [],
    sandbox_ports: [],
    config: []
  ]

  @typedoc """
  `services` are refs (`Services.ref/0`: name, placement, delete grace), never
  specs — they are persisted, and a spec carries env and files. They and
  `sandbox_ports` round-trip through the sandbox Pod's annotations, so a
  handle `list_live/1` rebuilds can still derive every object to delete.
  """
  @type t :: %__MODULE__{
          pod_name: String.t() | nil,
          namespace: String.t() | nil,
          cluster_id: binary() | nil,
          image: String.t() | nil,
          tee_path: String.t(),
          fifo_path: String.t(),
          env_path: String.t(),
          session_key: String.t() | nil,
          owner: String.t() | nil,
          sweep_after_ms: non_neg_integer() | nil,
          services: [Services.ref()],
          sandbox_ports: [pos_integer()],
          config: keyword()
        }

  @impl true
  @doc false
  @spec reattachable?() :: true
  def reattachable?, do: true

  @impl true
  defdelegate provision(opts), to: Provision

  # --- exec ---

  # `tee` opens the tee file `O_TRUNC`, so a second `exec/4` silently truncates
  # it — after which `tail -c +N` restarts from a new byte 0 and *every*
  # persisted cursor points at the wrong place. Nothing prevented that, and the
  # damage is invisible: no error, just a session replaying or skipping output.
  # `Backend.Sandboxd` already answers 409 for this, so refusing here makes the
  # two backends agree.
  #
  # The guard rides on the env-file write rather than costing its own round trip,
  # and it must come *before* that write for a second reason: a refused exec must
  # not re-plant the credential file, because only the launcher unlinks it and a
  # refused launch would leave the secret sitting in the sandbox.
  @impl true
  def exec(%__MODULE__{pod_name: name} = handle, executable, args, env) when is_binary(name) do
    with :ok <- write_env_file(handle, env) do
      case API.exec_once(
             handle.config,
             name,
             ["/bin/sh", "-c", launch_command(handle, executable, args)],
             container: Pod.container_name()
           ) do
        {:ok, _output} -> {:ok, handle}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def exec(%__MODULE__{}, _executable, _args, _env), do: {:error, :not_provisioned}

  # Two facts here are load-bearing:
  #
  #   * `exec 3<> fifo` holds a read-write fd open for the life of the pipeline,
  #     so no writer detaching is ever observable as EOF by the CLI. The plain
  #     `< fifo` form dies on the first prompt and takes the CLI with it.
  #   * The env file is sourced AND unlinked before the CLI starts, so the
  #     secret cannot be read back out of the sandbox afterwards. It never
  #     entered argv either -- it arrived over the exec stdin channel.
  #
  # `setsid ... </dev/null >/dev/null 2>&1 &` reparents the pipeline to PID 1 so
  # it outlives this exec session, which is what makes the exec "detached" in
  # the absence of Docker's `Detach: true`.
  defp launch_command(handle, executable, args) do
    argv = Enum.map_join([executable | args], " ", &Shell.escape/1)
    status = Shell.escape(Pod.status_path(handle))
    staging = Shell.escape(Pod.status_path(handle) <> ".partial")
    pid = Shell.escape(Pod.launcher_pid_path(handle))

    # Four things happen in this order, and the order is the whole point.
    #
    # `echo $$ > pid` first, and before the CLI exists, so PID 1 can tell "the
    # launcher has not started yet" from "the launcher is gone". `$$` is this
    # shell, which is the process that survives the pipeline and runs the `mv`;
    # if it dies, no status will ever arrive and PID 1 needs to know that.
    #
    # `{ CLI; echo $? > staging; } | tee` captures the CLI's own status, not the
    # pipeline's. `$?` after a bare pipeline is `tee`'s status, which is 0 even
    # when the CLI died — POSIX sh has no PIPESTATUS to reach for.
    #
    # The `mv` runs only once the pipeline has finished, which means `tee` has
    # flushed. Writing the final path directly would let PID 1 see the status,
    # exit, and take the container down while `tee` still had buffered bytes —
    # silently truncating the tail of the session's output. `mv` is atomic within
    # a filesystem, so PID 1 never observes a partial file either.
    pipeline =
      "echo $$ > #{pid}; " <>
        ". #{Shell.escape(handle.env_path)}; rm -f #{Shell.escape(handle.env_path)}; " <>
        "exec 3<> #{Shell.escape(handle.fifo_path)}; " <>
        "{ #{argv} <&3; echo $? > #{staging}; } | tee #{Shell.escape(handle.tee_path)}; " <>
        "mv -f #{staging} #{status}"

    "setsid sh -c #{Shell.escape(pipeline)} </dev/null >/dev/null 2>&1 &"
  end

  # The exec websocket's stdin keeps the bytes out of argv and the Pod
  # object. `umask 077` means the file is 0600 from the instant it exists.
  defp write_env_file(handle, env) do
    payload =
      env
      |> Credentials.apply_credentials(handle.config)
      |> Enum.map_join("\n", fn {k, v} -> "export #{k}=#{Shell.escape(v)}" end)
      |> Kernel.<>("\n")

    handle.config
    |> API.exec_stdin(
      handle.pod_name,
      ["/bin/sh", "-c", env_write_command(handle, byte_size(payload))],
      payload,
      container: Pod.container_name()
    )
    |> case do
      {:error, {:k8s, {:exit_status, 99}}} -> {:error, {:k8s, :already_started}}
      other -> other
    end
  end

  @doc false
  # Doc-false public because two things in this one string are load-bearing and
  # neither is visible from the outside; both are asserted in
  # kubernetes_unit_test.exs.
  #
  # `head -c N`, not `cat`. `cat` ends only on stdin EOF, and the only way to
  # signal EOF is to close the websocket — which makes the API server tear the
  # exec down *before* it writes the channel-3 status, so a write that failed
  # reported success and the CLI started with no credentials. Measured; see
  # `API.exec_stdin/5`. Reading exactly the payload makes the command
  # self-terminating, so the status arrives on its own.
  #
  # The already-started guard comes FIRST, before anything is written. A refused
  # second `exec/4` must not re-plant the credential file, because only the
  # launcher unlinks it — a refused launch would leave the secret on disk.
  # 99 is out of the way of anything `head` or `sh` produces by itself, so the
  # code is unambiguous evidence of the guard rather than of a failed write.
  def env_write_command(handle, byte_count) do
    "if [ -e #{Shell.escape(Pod.launcher_pid_path(handle))} ] || " <>
      "[ -e #{Shell.escape(Pod.status_path(handle))} ]; then exit 99; fi; " <>
      "umask 077; head -c #{byte_count} > #{Shell.escape(handle.env_path)}"
  end

  # --- write ---

  # The frame travels the exec websocket's stdin channel, exactly like the env
  # file, rather than argv. In argv (`printf %s <escaped> >> fifo`, as this used
  # to be) one frame was capped by Linux's MAX_ARG_STRLEN of 128 KiB per argv
  # string, and an SDK MCP tool result can exceed it. Over stdin there is no
  # size limit, and the frame is no longer an attacker-influenced string inside
  # an `sh -c` script at all: the only interpolations are a byte count and the
  # FIFO path. `head -c N`, not `cat`, for the reason given at
  # `env_write_command/2`: the command must end on its own so channel 3 arrives.
  #
  # Ordering holds because `exec_stdin/5` returns only after channel 3, i.e.
  # after `head` has written the whole frame and exited.
  @impl true
  def write(%__MODULE__{pod_name: name} = handle, data) when is_binary(name) do
    payload = IO.iodata_to_binary(data)
    command = "head -c #{byte_size(payload)} >> #{Shell.escape(handle.fifo_path)}"

    case API.exec_stdin(handle.config, name, ["/bin/sh", "-c", command], payload,
           container: Pod.container_name()
         ) do
      :ok -> :ok
      # A timeout here is not a failure, it is an *unknown*. `bounded/2` kills the
      # exec task brutally and the Mint socket dies with it, but the API server
      # may already have run the `head` — so the frame may or may not be in the
      # FIFO. Reported as a generic timeout, the obvious response is to retry,
      # which delivers the prompt twice. Naming it lets a caller decide.
      {:error, {:k8s, :exec_timeout}} -> {:error, {:k8s, :write_indeterminate}}
      {:error, reason} -> {:error, reason}
    end
  end

  def write(%__MODULE__{}, _data), do: {:error, :not_provisioned}

  # --- read / reattach ---

  @impl true
  def reader_acks?, do: true

  @impl true
  defdelegate start_reader(handle, session_pid, cursor), to: Reader

  @impl true
  defdelegate reattach(handle, cursor), to: Status

  @impl true
  defdelegate await_exit(handle, timeout), to: Status

  @impl true
  defdelegate alive?(handle), to: Status

  @impl true
  defdelegate destroy(handle), to: Teardown

  @impl true
  def scrub(%__MODULE__{} = handle) do
    # A loaded kubeconfig is evidence of the original cluster, but also
    # carries client keys. Fingerprint it before dropping it on migration.
    id = Map.get(handle, :cluster_id) || Sandbox.legacy_cluster_id(handle.config)

    config =
      Keyword.take(handle.config, [
        :namespace,
        :timeout,
        :exec_timeout,
        :pod_poll_ms,
        :max_inflight_bytes,
        :destroy_margin_ms
      ])

    config =
      if handle.namespace, do: Keyword.put(config, :namespace, handle.namespace), else: config

    Map.put(%{handle | config: config}, :cluster_id, id)
  end

  @impl true
  defdelegate list_live(opts), to: Inventory

  @impl true
  defdelegate list_inventory(opts), to: Inventory

  @impl true
  @doc """
  Delete the session objects a crash left behind, for `CrowdControl.Reaper`.

  `provision/1` creates a session's ConfigMaps, Secrets, NetworkPolicies
  (the sandbox's own `<pod>-deny-all` among them), Services and service Pods
  *before* its sandbox Pod, and `destroy/1` finds them through the sandbox
  Pod's annotation — so a VM dying between the two leaves objects nothing
  will ever name. This finds them by label instead: every object with
  `crowd_control.role` `service`, `service-config` or `service-secret` (or
  `sandbox`, for a NetworkPolicy) and this owner's hash, whose session has
  no live Pod (a sandbox Pending or Running, or any of its Pods still
  terminating — a terminating Pod still runs and still needs its policy),
  whose raw `crowd_control.owner` annotation matches exactly (the hash is a
  selector, not proof), and that is past both `:provision_timeout` plus
  `:orphan_margin_ms` (default a minute) and its own
  `crowd_control.sweep_after_ms` annotation — the provisioning session's
  `:provision_timeout` plus its margin, which may be longer — so an
  in-flight provision is never swept from under itself.

  It also deletes a finished sandbox Pod (any role but `service`, phase
  `Succeeded` or `Failed`, and not already being deleted), held to the same
  owner, session and window checks, but with its age counted from when it
  finished — the latest `finishedAt` of its containers and init containers,
  else its creation — so a session still reading its exit code has the
  whole floor after the Pod ends. A sandbox Pod the reaper's `destroy/1`
  failed on, and whose record it then dropped, is named by nothing else.

  All five lists must succeed before anything is deleted; any failure is
  returned and nothing is touched. Returns how many objects, finished
  sandbox Pods included, were deleted (404 included: something else got
  there first).
  """
  @spec sweep_orphans(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate sweep_orphans(config), to: Inventory

  @impl true
  @doc """
  Milliseconds since the Pod was created, from its label.

  `nil` when the label is missing or unparseable. `CrowdControl.Reaper` uses
  this for the grace period that keeps a mid-provision Pod from being reaped
  before its store record exists, so failing open here is deliberate.
  """
  @spec age_ms(t()) :: non_neg_integer() | nil
  defdelegate age_ms(handle), to: Inventory

  # --- manifest, policy and reader helpers ---

  @doc false
  @spec service_context(t()) :: Services.ctx()
  defdelegate service_context(handle), to: Pod

  @doc false
  @spec pod_manifest(t()) :: map()
  defdelegate pod_manifest(handle), to: Pod

  @doc false
  @spec pod_manifest(t(), [CrowdControl.Service.t()], %{String.t() => String.t()}) :: map()
  defdelegate pod_manifest(handle, services, ips), to: Pod

  @doc false
  @spec pod_name(String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  defdelegate pod_name(session_key), to: Sandbox

  @doc false
  @spec owner_label(String.t() | nil) :: String.t()
  defdelegate owner_label(owner), to: Sandbox

  @doc false
  @spec object_annotations(%{
          required(:owner) => String.t() | nil,
          optional(:sweep_after_ms) => non_neg_integer() | nil,
          optional(atom()) => term()
        }) :: %{String.t() => String.t()}
  defdelegate object_annotations(session), to: Sandbox

  @doc false
  @spec validate_network!(keyword()) :: :ok | {:error, term()}
  defdelegate validate_network!(config), to: Policy

  @doc false
  @spec validate_runtime!(keyword()) :: :ok | {:error, term()}
  defdelegate validate_runtime!(config), to: Pod

  @doc false
  @spec network_policy_manifest(t(), [CrowdControl.Service.t()]) :: map()
  defdelegate network_policy_manifest(handle, services \\ []), to: Policy

  @doc false
  @spec ensure_versions(keyword(), [CrowdControl.VersionGate.feature()]) :: :ok | {:error, term()}
  defdelegate ensure_versions(config, features), to: Provision

  @doc false
  @spec probe_verdict(map(), map() | nil) :: {:ok, boolean()} | {:error, term()}
  defdelegate probe_verdict(guarded, control), to: Policy

  @doc false
  @spec probe_manifest(String.t(), String.t(), keyword()) :: map()
  defdelegate probe_manifest(name, namespace, config), to: Policy

  @doc false
  @spec liveness(t()) :: :running | :terminal | :unknown
  defdelegate liveness(handle), to: Status

  @doc false
  defdelegate attach_stream(state, podexec), to: Reader

  @doc false
  defdelegate memoized_liveness(state), to: Reader

  @doc false
  defdelegate wait_until(state, deadline), to: Reader
end
