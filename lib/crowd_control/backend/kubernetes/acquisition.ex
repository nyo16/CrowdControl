defmodule CrowdControl.Backend.Kubernetes.Acquisition do
  @moduledoc false

  alias CrowdControl.Backend.Kubernetes.API
  alias CrowdControl.Store

  @attempt "crowd_control.acquire_id"
  @operations %{
    config_map: {&API.create_config_map/2, &API.get_config_map/2},
    secret: {&API.create_secret/2, &API.get_secret/2},
    network_policy: {&API.create_network_policy/2, &API.get_network_policy/2},
    service: {&API.create_service/2, &API.get_service/2},
    pod: {&API.create_pod/2, &API.get_pod/2}
  }

  # A Service, Pod and NetworkPolicy can all have the very same name. Track
  # kind as well, and never put a manifest (potentially a Secret) in the log.
  def new(config), do: %{config: config, attempt: Store.new_key(), owned: MapSet.new()}

  def check(state, :ok), do: {:ok, state}
  def check(state, {:error, reason}), do: {:error, reason, state}

  def create_each(state, kind, items, manifest) do
    Enum.reduce_while(items, {:ok, state}, fn item, {:ok, state} ->
      case create(state, kind, manifest.(item)) do
        {:ok, state, _object} -> {:cont, {:ok, state}}
        {:error, _, _} = error -> {:halt, error}
      end
    end)
  end

  def create(state, kind, manifest) do
    {post, get} = Map.fetch!(@operations, kind)
    name = manifest["metadata"]["name"]
    manifest = put_in(manifest, ["metadata", "annotations", @attempt], state.attempt)

    case post.(state.config, manifest) do
      {:ok, object} ->
        {:ok, record(state, kind, name), object}

      {:error, reason} ->
        state = if ambiguous?(reason), do: reconcile(state, kind, name, get), else: state
        {:error, reason, state}
    end
  end

  defp record(state, kind, name), do: %{state | owned: MapSet.put(state.owned, {kind, name})}

  defp ambiguous?({:k8s, {:http_status, status, _}}), do: status >= 500
  defp ambiguous?({:k8s, {kind, _}}), do: kind in [:transport, :exception, :exit]

  # A timed-out POST may have committed. Same session and owner are not
  # evidence: both can be identical on a concurrent or repeated provision.
  defp reconcile(state, kind, name, get) do
    case get.(state.config, name) do
      {:ok, object} -> if ours?(state, object), do: record(state, kind, name), else: state
      {:error, _} when kind == :pod -> Map.put(state, :unconfirmed_pod, name)
      {:error, _} -> state
    end
  end

  def ours?(state, object),
    do: get_in(object, ["metadata", "annotations", @attempt]) == state.attempt
end
