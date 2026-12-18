defmodule CrowdControl.Backend.Kubernetes.Sandbox do
  @moduledoc false

  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Services
  alias CrowdControl.Store

  @default_tee "/var/log/cc/out.jsonl"
  @default_fifo "/var/run/cc.fifo"
  @default_env "/var/run/cc.env"

  @default_provision_timeout 120_000

  # Past the provision window: `provision/1` spends at most one
  # `:provision_timeout` between its first service object and the sandbox Pod
  # (the readiness wait shares one deadline), and the margin covers the create
  # round trips either side of it. Both the sweep's floor and the
  # `crowd_control.sweep_after_ms` stamp add it; `:orphan_margin_ms`
  # overrides it (mainly for tests).
  @orphan_margin_ms 60_000

  @sweep_after_annotation "crowd_control.sweep_after_ms"

  @rfc1123 ~r/\A[a-z0-9]([-a-z0-9]*[a-z0-9])?\z/

  def new_handle(opts, session_key, pod_name, namespace, image) do
    %Kubernetes{
      pod_name: pod_name,
      namespace: namespace,
      image: image,
      tee_path: opts[:tee_path] || @default_tee,
      fifo_path: opts[:fifo_path] || @default_fifo,
      env_path: opts[:env_path] || @default_env,
      session_key: session_key,
      owner: opts[:owner] || Store.owner_id(),
      config: opts
    }
  end

  # --- naming and ownership ---

  @doc false
  # `Store.new_key/0` is 32 lowercase hex chars, so "cc-" <> key is 35 and
  # always a legal RFC 1123 label. Deterministic beats `generateName:`: a double
  # provision then fails with a detectable 409 Conflict instead of silently
  # leaving two live, billed Pods. Callers that supply their own :session_key
  # are validated rather than trusted.
  @spec pod_name(String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def pod_name(session_key) when is_binary(session_key) do
    name = "cc-" <> session_key

    if byte_size(name) <= 63 and Regex.match?(@rfc1123, name) do
      {:ok, name}
    else
      {:error, {:k8s, {:invalid_name, session_key}}}
    end
  end

  def pod_name(session_key), do: {:error, {:k8s, {:invalid_name, session_key}}}

  @doc false
  # `Store.owner_id/0` defaults to `to_string(node())` = "nonode@nohost", which
  # the API server rejects as a label value ('@' is illegal). Sanitizing would
  # be lossy, and two owners collapsing to one label would let one node's reaper
  # destroy another's Pods -- so the label is a hash used purely as a selector,
  # and the raw owner round-trips through an annotation, where values are
  # unconstrained. Reaper.owned_by?/3's local re-check still compares exact
  # strings; both gates stay honest.
  @spec owner_label(String.t() | nil) :: String.t()
  def owner_label(owner) do
    :sha256
    |> :crypto.hash(to_string(owner))
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end

  # A loaded kubeconfig contains the original endpoint. A pipeline/module
  # would resolve against today's environment, so it cannot identify old Pods.
  def legacy_cluster_id(config) do
    if match?(%{__struct__: Kubereq.Kubeconfig}, config[:kubeconfig]), do: cluster_id(config)
  end

  def cluster_id(opts) do
    if url = API.cluster_url(opts), do: :crypto.hash(:sha256, url)
  end

  def handle_from_pod(pod, opts, owner) do
    metadata = pod["metadata"] || %{}
    labels = metadata["labels"] || %{}
    annotations = metadata["annotations"] || %{}
    container = pod |> get_in(["spec", "containers"]) |> List.wrap() |> List.first() || %{}

    %Kubernetes{
      cluster_id: cluster_id(opts),
      pod_name: metadata["name"],
      namespace: metadata["namespace"],
      image: container["image"],
      tee_path: sandbox_path(annotations, opts, :tee_path, @default_tee),
      fifo_path: sandbox_path(annotations, opts, :fifo_path, @default_fifo),
      env_path: sandbox_path(annotations, opts, :env_path, @default_env),
      session_key: labels["crowd_control.session"],
      owner: annotations["crowd_control.owner"] || owner,
      services: Services.decode_refs(annotations["crowd_control.services"]),
      sandbox_ports: decode_ports(annotations["crowd_control.sandbox_ports"]),
      config: opts
    }
  end

  # From the Pod, not from `opts`: these are facts about how this sandbox was
  # provisioned, and a byte offset is only meaningful against the file it was
  # measured in. A handle rebuilt from `opts` alone resumed a session with a
  # custom `:tee_path` against the default path — a file that does not exist.
  #
  # The `opts` fallback covers Pods that were already running when the
  # annotations shipped, and the module defaults cover the rest.
  defp sandbox_path(annotations, opts, key, default) do
    annotations["crowd_control.#{key}"] || opts[key] || default
  end

  def encode_ports([]), do: nil
  def encode_ports(ports), do: Enum.join(ports, ",")

  defp decode_ports(annotation) when is_binary(annotation) do
    annotation
    |> String.split(",", trim: true)
    |> Enum.flat_map(fn part ->
      case Integer.parse(part) do
        {port, ""} when port in 1..65_535 -> [port]
        _ -> []
      end
    end)
  end

  defp decode_ports(_annotation), do: []

  def provision_timeout(config), do: config[:provision_timeout] || @default_provision_timeout

  # When this session's objects stop being in-flight, for `Inventory.sweep_orphans/1`:
  # its first object is created now, and the sandbox Pod — after which the
  # session is live — at most one `:provision_timeout` later. The reaper's own
  # floor uses *its* `:provision_timeout`, which a session may exceed.
  def sweep_after(opts) do
    System.system_time(:millisecond) + provision_timeout(opts) +
      orphan_margin(opts)
  end

  def orphan_margin(config), do: config[:orphan_margin_ms] || @orphan_margin_ms

  # The provisioning session's own window, stamped on the object: the
  # reaper's `:provision_timeout` is not necessarily the session's. Absent or
  # unreadable, it adds nothing to the floor.
  def stamped_sweep_after(object) do
    with value when is_binary(value) <-
           get_in(object, ["metadata", "annotations", @sweep_after_annotation]),
         {ms, ""} <- Integer.parse(value) do
      ms
    else
      _ -> 0
    end
  end

  @doc false
  # The annotations on every object a session creates, from anything carrying
  # `:owner` and optionally `:sweep_after_ms` (a handle, a `Services` ctx):
  # the raw owner `Inventory.sweep_orphans/1` re-checks, since the label is only a hash,
  # and, once `provision/1` has stamped one, the wall-clock millisecond before
  # which the sweep leaves the object alone.
  @spec object_annotations(%{
          required(:owner) => String.t() | nil,
          optional(:sweep_after_ms) => non_neg_integer() | nil,
          optional(atom()) => term()
        }) :: %{String.t() => String.t()}
  def object_annotations(session) do
    annotations = %{"crowd_control.owner" => to_string(session.owner)}

    case Map.get(session, :sweep_after_ms) do
      ms when is_integer(ms) ->
        Map.put(annotations, @sweep_after_annotation, Integer.to_string(ms))

      nil ->
        annotations
    end
  end

  def parse_age(created) when is_binary(created) do
    case Integer.parse(created) do
      {ms, ""} -> max(System.system_time(:millisecond) - ms, 0)
      _ -> nil
    end
  end

  def parse_age(_), do: nil
end
