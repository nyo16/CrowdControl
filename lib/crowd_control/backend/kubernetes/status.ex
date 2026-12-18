defmodule CrowdControl.Backend.Kubernetes.Status do
  @moduledoc false

  alias CrowdControl.Backend.Kubernetes
  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Backend.Kubernetes.Sandbox

  # A Pod stuck in one of these will never become Running on its own, so waiting
  # out :provision_timeout tells the caller nothing it could act on.
  @fatal_waiting [
    "ImagePullBackOff",
    "ErrImagePull",
    "CreateContainerConfigError",
    "InvalidImageName"
  ]

  defguard fatal_waiting?(reason) when reason in @fatal_waiting

  def reattach(%Kubernetes{pod_name: name} = handle, _cursor) when is_binary(name) do
    # Confirm the Pod is still there AND still running before the caller commits
    # to it; the reader is started separately via start_reader/3. A Pod object
    # that exists but has Succeeded or Failed cannot be exec'd into, so
    # "it resolves" is not the same question as "it is usable".
    with :ok <- verify_target(handle),
         {:ok, pod} <- API.get_pod(handle.config, name) do
      case phase(pod) do
        "Running" -> {:ok, handle}
        other -> {:error, {:k8s, {:not_running, other}}}
      end
    end
  end

  def reattach(%Kubernetes{}, _cursor), do: {:error, :not_provisioned}

  # Direct reattach can use the process's default kubeconfig. Do not let a
  # change of context redirect it to a same-named Pod in another cluster.
  defp verify_target(handle) do
    saved = Map.get(handle, :cluster_id)

    if saved &&
         (saved != Sandbox.cluster_id(handle.config) or
            handle.namespace != API.namespace(handle.config)) do
      {:error, {:k8s, :target_mismatch}}
    else
      :ok
    end
  rescue
    e -> {:error, {:k8s, API.exception_reason(e)}}
  end

  def await_exit(%Kubernetes{pod_name: name} = handle, _timeout) when is_binary(name) do
    case API.get_pod(handle.config, name) do
      {:ok, pod} ->
        cond do
          phase(pod) == "Running" ->
            :timeout

          code = exit_code(pod) ->
            {:ok, code}

          true ->
            # An evicted or preempted Pod has a terminal phase and no container
            # status at all. That is "exited, status unknown" -- reporting
            # :timeout instead would leave the Reaper never pruning the record.
            {:ok, nil}
        end

      {:error, {:k8s, {:not_found, _}}} ->
        {:ok, nil}

      {:error, _reason} ->
        :timeout
    end
  end

  def await_exit(%Kubernetes{}, _timeout), do: :timeout

  def alive?(%Kubernetes{} = handle), do: liveness(handle) == :running

  @doc false
  # Tri-state, because the boolean the `Backend` callback requires cannot express
  # the difference between "the Pod is gone" and "the API server did not answer",
  # and the reader must not treat those the same.
  #
  # `alive?/1` collapsing `{:error, _}` to `false` meant one throttled or
  # timed-out liveness GET — a 429, a 500, a DNS blip — ended a live session and
  # orphaned a billed Pod. `await_exit/2` already fails *open* on the same error,
  # so the boolean was the inconsistent one.
  #
  # Only `:terminal` justifies EOF. `:unknown` means ask again later.
  @spec liveness(Kubernetes.t()) :: :running | :terminal | :unknown
  def liveness(%Kubernetes{pod_name: name} = handle) when is_binary(name) do
    case API.get_pod(handle.config, name) do
      {:ok, pod} ->
        cond do
          # A Pod being deleted is going away even while it still reports
          # Running, and reconnecting into it just races the deletion.
          get_in(pod, ["metadata", "deletionTimestamp"]) -> :terminal
          phase(pod) == "Running" -> :running
          phase(pod) in ["Failed", "Succeeded"] -> :terminal
          true -> :unknown
        end

      # 404 is the one error that genuinely means gone.
      {:error, {:k8s, {:not_found, _}}} ->
        :terminal

      {:error, _reason} ->
        :unknown
    end
  end

  def liveness(%Kubernetes{}), do: :terminal

  def phase(pod), do: get_in(pod, ["status", "phase"])

  # Both status lists, init first.
  #
  # This was a real misdiagnosis: the init container shares the sandbox image, so
  # an unpullable image fails on the *init* container and its status lands in
  # `initContainerStatuses` while `containerStatuses` is still absent. Reading
  # only the latter meant `settled?/1` never saw `ImagePullBackOff`, the watch
  # never settled, and a broken image reference surfaced as a 25-second
  # `:provision_timeout` instead of an immediate `{:pod_not_ready,
  # "ImagePullBackOff"}`. Init first because it runs first, so its failure is
  # both the earlier and the more specific one.
  def waiting_reason(pod), do: waiting_field(pod, "reason")

  def waiting_message(pod), do: waiting_field(pod, "message")

  defp waiting_field(pod, field) do
    ["initContainerStatuses", "containerStatuses"]
    |> Enum.flat_map(&(pod |> get_in(["status", &1]) |> List.wrap()))
    |> Enum.find_value(fn status -> get_in(status, ["state", "waiting", field]) end)
  end

  defp exit_code(pod) do
    pod
    |> get_in(["status", "containerStatuses"])
    |> List.wrap()
    |> List.first()
    |> case do
      nil -> nil
      status -> get_in(status, ["state", "terminated", "exitCode"])
    end
  end
end
