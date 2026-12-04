defmodule CrowdControl.Reaper do
  @moduledoc """
  Reconciles live sandboxes against stored session records.

  A session crash never starts another CLI. If a remote sandbox survives,
  it can keep running and incurring charges. Configure its backend here to
  recover recorded sessions and collect orphans.

  ## Reconciliation

  Each successful `list_live/1` is authoritative only for its own inventory:

  | live? | stored? | action |
  |---|---|---|
  | yes | yes | reattach unless a session on this node already owns the key |
  | yes | no  | **orphan** — `destroy/1` it unless the key is held locally or within grace |
  | no  | yes | stale record — unless the key is held locally, attempt destroy, then delete the record |

  A stale record is pruned only when `c:CrowdControl.Backend.list_inventory/1`
  positively attributes it to the listed target. Legacy records without enough
  target identity and custom backends without the callback are not pruned.
  A key reported by multiple sandboxes is left untouched, not arbitrarily
  attached or destroyed.

  Runs once at boot and then every `:sweep_interval` (default 5 minutes).

  ## Fail-open, always

  A backend whose `list_live/1` returns an error is **skipped** with a warning.
  It is never treated as "nothing is live". That misreading is the single most
  dangerous bug available here: one unreachable daemon would make every running
  sandbox look like a stale record, and the sweep would delete the lot. Every
  destructive branch requires positive evidence.

  ## Two-node safety

  Every sandbox carries its owner (`CrowdControl.Store.owner_id/0`, default
  `to_string(node())`), `list_live/1` filters on it, and the reaper only ever
  destroys sandboxes matching its own owner. Use distinct owners on independent
  nodes. The live attachment registry is node-local: nodes sharing a store
  and an owner need external coordination so only one reconciles that owner.

  `CrowdControl.Backend.Docker` stamps it as a `crowd_control.owner` label.
  `CrowdControl.Backend.Kubernetes` cannot: `nonode@nohost` is not a legal
  Kubernetes label value, and sanitizing it is lossy in exactly the way that
  lets one node's reaper destroy another's Pods. So it puts the raw owner in a
  `crowd_control.owner` *annotation*, whose values are unconstrained, and a
  sha256 prefix in a `crowd_control.owner_hash` label for the server-side
  selector. `owned_by?/3`'s local re-check still compares raw owners exactly,
  because `list_live/1` rebuilds each handle's owner from the annotation.

  A `:reap_grace_ms` window (default 60s), measured against the
  `crowd_control.created_at` label, protects a container created by a node that
  has not yet written its store record from being destroyed mid-provision.

  ## Objects beside the sandbox

  A backend that creates objects *before* its sandbox — `Backend.Kubernetes`
  with `:services` makes ConfigMaps, NetworkPolicies, Services and Pods first —
  can leave them behind when it dies in between, with no sandbox for
  `list_live/1` to report. Such a backend exports `sweep_orphans/1`, and each
  sweep calls it after that backend's `list_live/1` succeeded (never after a
  failure — the same positive-evidence rule), failing open: an error is logged
  and nothing is deleted. The backend re-checks the raw owner of every object
  itself, as `owned_by?/3` does here, and applies its own age floor. The count
  is reported as `swept`.

  ## Configuration

      config :crowd_control,
        reaper: [
          backends: [{CrowdControl.Backend.Docker, image: "my-cli:latest"}],
          sweep_interval: :timer.minutes(5),
          reap_grace_ms: 60_000,
          reattach: true
        ]

  With no `:backends` configured the reaper starts and does nothing — there is
  no remote state to reconcile, which is the correct default for the local
  backend.
  """

  use GenServer

  require Logger

  alias CrowdControl.{Backend, Session, Store}

  @default_sweep_interval :timer.minutes(5)
  @default_grace_ms 60_000

  # --- Public API ---

  @doc false
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Run a reconciliation sweep now and return what it did.

  Synchronous; mainly for tests and operational pokes. The default
  `timeout` is `:infinity` because a sweep runs every orphan's `destroy/1`
  in turn, and a destroy may block for as long as its backend needs to tear
  down safely — `CrowdControl.Backend.Kubernetes` waits out a drained Pod's
  grace plus 10 s (about 50 s for the log shipper's defaults) before it
  deletes the Pod's NetworkPolicy. A fixed bound would expire mid-sweep,
  exit the caller and leave the sweep running anyway. Pass a finite
  `timeout` to bound the wait instead.
  """
  @spec sweep(GenServer.server(), timeout()) :: %{
          reattached: non_neg_integer(),
          destroyed: non_neg_integer(),
          pruned: non_neg_integer(),
          skipped: non_neg_integer(),
          swept: non_neg_integer()
        }
  def sweep(server \\ __MODULE__, timeout \\ :infinity) do
    GenServer.call(server, :sweep, timeout)
  end

  # --- GenServer ---

  @impl true
  def init(opts) do
    config = Keyword.merge(configured(), opts)

    state = %{
      backends: Keyword.get(config, :backends, []),
      sweep_interval: Keyword.get(config, :sweep_interval, @default_sweep_interval),
      grace_ms: Keyword.get(config, :reap_grace_ms, @default_grace_ms),
      reattach?: Keyword.get(config, :reattach, true),
      supervisor: Keyword.get(config, :supervisor, CrowdControl.SessionSupervisor)
    }

    # Boot reconciliation runs out-of-band so a slow or unreachable daemon
    # cannot block application startup. Disable with `sweep_on_boot: false` when
    # you want to drive sweeps yourself (tests do).
    if state.backends != [] and Keyword.get(config, :sweep_on_boot, true) do
      send(self(), :sweep)
    end

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_call(:sweep, _from, state) do
    {:reply, reconcile(state), state}
  end

  @impl true
  def handle_info(:sweep, state) do
    if state.backends != [], do: reconcile(state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # --- Reconciliation ---

  defp reconcile(state) do
    empty = %{reattached: 0, destroyed: 0, pruned: 0, skipped: 0, swept: 0}

    state.backends
    |> Enum.map(&normalize_backend/1)
    |> Enum.uniq()
    |> Enum.group_by(
      fn {module, config} -> {module, config[:owner] || Store.owner_id()} end,
      &elem(&1, 1)
    )
    |> Enum.reduce(empty, fn {{module, owner}, configs}, acc ->
      {listings, acc} =
        Enum.reduce(configs, {[], acc}, fn config, result ->
          discover(module, Keyword.put(config, :owner, owner), result)
        end)

      # A key may be duplicated within a listing or across configured targets.
      # See every successful listing before making an irreversible decision.
      seen = Enum.reduce(listings, %{}, &index_live_keys/2)

      complete? = length(listings) == length(configs)

      Enum.reduce(listings, acc, fn {config, live, match}, counts ->
        result = do_reconcile(state, module, owner, {match, complete?}, live, seen)
        merge(counts, Map.put(result, :swept, sweep_orphans(module, config)))
      end)
    end)
  end

  defp index_live_keys({_config, live, _match}, seen) do
    Enum.reduce(live, seen, fn handle, keys ->
      Map.update(keys, session_key(handle), :unique, fn _ -> :ambiguous end)
    end)
  end

  defp discover(module, config, {listings, counts}) do
    case safe_list_live(module, config) do
      {:ok, live, match} ->
        {[{config, live, match} | listings], counts}

      {:error, _reason} ->
        # FAIL-OPEN. Never infer "nothing is live" from a failed listing --
        # doing so would destroy every running sandbox on the next sweep.
        Logger.warning(
          "Reaper: #{inspect(module)} inventory listing failed; " <>
            "skipping this backend. No sandboxes will be destroyed or pruned."
        )

        {listings, %{counts | skipped: counts.skipped + 1}}
    end
  end

  defp do_reconcile(state, module, owner, match, live, seen) do
    records = records_for(module, owner)

    live_by_key =
      for handle <- live,
          key = session_key(handle),
          is_binary(key) and seen[key] == :unique and owned_by?(handle, owner, key),
          into: %{},
          do: {key, handle}

    stored_keys = MapSet.new(records, & &1.key)

    unattached = Enum.reject(records, &Session.attached?(&1.key))
    reattached = reattach_all(state, match, unattached, live_by_key)
    destroyed = destroy_orphans(state, module, live_by_key, stored_keys)
    pruned = prune_stale(module, match, unattached, seen)

    %{reattached: reattached, destroyed: destroyed, pruned: pruned, skipped: 0}
  end

  # See "Objects beside the sandbox". Runs after the reconciliation above, so
  # a stale record's `destroy/1` has already had its chance to remove the
  # objects by name.
  defp sweep_orphans(module, config) do
    if function_exported?(module, :sweep_orphans, 1) do
      case safe_sweep(module, config) do
        {:ok, count} ->
          count

        {:error, reason} ->
          Logger.warning(
            "Reaper: #{inspect(module)} sweep_orphans failed (#{inspect(reason)}); " <>
              "nothing was swept."
          )

          0
      end
    else
      0
    end
  end

  defp safe_sweep(module, config) do
    Backend.safe(fn -> module.sweep_orphans(config) end, {:error, :sweep_orphans_exited})
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  # live + stored -> reattach
  defp reattach_all(%{reattach?: false}, _match, _records, _live), do: 0

  defp reattach_all(state, match, records, live_by_key) do
    records
    |> Enum.filter(fn record ->
      Map.has_key?(live_by_key, record.key) and recovery_handle(match, record) != :skip
    end)
    |> Enum.count(fn record ->
      # Discovery supplies the current handle; the child reads the cursor from
      # the store after it has claimed the key. Its start cannot provision.
      recovery = {:recover, record.key, Map.fetch!(live_by_key, record.key)}

      case DynamicSupervisor.start_child(state.supervisor, {Session, recovery}) do
        {:ok, _pid} ->
          Logger.info("Reaper: reattached session #{record.key}")
          true

        {:error, {:already_started, _pid}} ->
          false

        :ignore ->
          false

        {:error, reason} ->
          Logger.warning("Reaper: failed to reattach #{record.key}: #{inspect(reason)}")
          false
      end
    end)
  end

  # live + not stored -> orphan
  defp destroy_orphans(state, module, live_by_key, stored_keys) do
    live_by_key
    |> Enum.filter(fn {key, _handle} ->
      not MapSet.member?(stored_keys, key) and not Session.attached?(key)
    end)
    |> Enum.count(fn {key, handle} ->
      if within_grace?(module, handle, state.grace_ms) do
        Logger.debug("Reaper: #{inspect(key)} is inside the grace window; leaving it alone")
        false
      else
        Logger.info("Reaper: destroying orphaned sandbox #{inspect(key)}")
        module.destroy(handle)
        true
      end
    end)
  end

  # Ownership is filtered daemon-side by `list_live/1`, but destruction is
  # irreversible and this is the last gate before it, so re-check locally rather
  # than trusting one filter. A backend whose handle has no `:owner` concept at
  # all falls through (there is nothing to check); a handle that HAS the field
  # but carries nil or a foreign owner is refused.
  defp owned_by?(handle, owner, key) do
    if is_map(handle) and Map.has_key?(handle, :owner) do
      case Map.get(handle, :owner) do
        ^owner ->
          true

        other ->
          Logger.warning(
            "Reaper: refusing to destroy #{inspect(key)} — owner #{inspect(other)} " <>
              "does not match #{inspect(owner)}"
          )

          false
      end
    else
      true
    end
  end

  # A container younger than the grace period may belong to a session that has
  # provisioned but not yet written its record. Destroying it would be a race
  # the caller cannot win.
  defp within_grace?(module, handle, grace_ms) do
    if function_exported?(module, :age_ms, 1) do
      case module.age_ms(handle) do
        age when is_integer(age) -> age < grace_ms
        # Unknown age -> assume young and skip. Fail-open again: a missed reap
        # costs one sweep interval, a wrong reap costs a live session.
        _ -> true
      end
    else
      false
    end
  end

  # stored + not live -> stale
  #
  # Destroying before deleting the record is load-bearing, and its absence was a
  # real leak: two Pods sat on a test cluster for 33 days.
  #
  # "Not live" does not mean "gone". Every backend's `list_live/1` reports what
  # is *reattachable* — `Backend.Kubernetes` filters to phase `Running`,
  # `Backend.Docker` lists with `all: false` — so a sandbox whose CLI exited
  # without `destroy/1` ever being called (a killed node, a crashed session)
  # becomes invisible here while its Pod object or exited container lives on
  # forever. Deleting only the record made the leak permanent *and*
  # unobservable, because the record was the last thing that knew the sandbox
  # existed.
  #
  # This is safe rather than merely useful: `c:CrowdControl.Backend.destroy/1`
  # is contractually idempotent and treats an already-gone resource as success,
  # so the common case (substrate really is gone) is one 404 per stale record.
  # It cannot destroy a *starting* sandbox either, which is the race the reap
  # grace window exists for: a record only exists after `provision/1` returned,
  # and `provision/1` does not return until the sandbox is running.
  defp prune_stale(module, match, records, seen) do
    records
    |> Enum.reject(&Map.has_key?(seen, &1.key))
    |> Enum.count(&prune_record(module, match, &1))
  end

  defp prune_record(module, match, record) do
    case recovery_handle(match, record) do
      {:ok, handle} ->
        Logger.info("Reaper: pruning stale record #{record.key} and destroying its sandbox")
        _ = Backend.safe(fn -> module.destroy(handle) end, :ok)
        Store.delete(record.key)
        true

      _ ->
        false
    end
  end

  # --- Helpers ---

  defp recovery_handle({match, complete?}, record) do
    key = session_key(record.handle)

    if (is_nil(key) or key == record.key) and owned_by?(record.handle, record.owner, record.key) do
      case Backend.safe(fn -> match.(record.handle) end, :skip) do
        {:ok, _} = proven -> proven
        :live_only when complete? -> :live_only
        _ -> :skip
      end
    else
      :skip
    end
  rescue
    # An older handle that a callback cannot interpret is not proof of
    # authority. Never log the handle or config (which may contain secrets).
    _ -> :skip
  end

  defp records_for(module, owner) do
    Enum.filter(Store.all(), &(&1.backend == module and &1.owner == owner))
  end

  defp session_key(handle) do
    case handle do
      %{session_key: key} when is_binary(key) -> key
      _ -> nil
    end
  end

  defp safe_list_live(module, config) do
    Backend.safe(fn -> Backend.list_inventory(module, config) end, {:error, :list_live_exited})
  rescue
    e -> {:error, {:exception, e.__struct__}}
  end

  defp normalize_backend({module, config}) when is_atom(module) and is_list(config),
    do: {module, config}

  defp normalize_backend(module) when is_atom(module), do: {module, []}

  defp configured, do: Application.get_env(:crowd_control, :reaper, [])

  defp schedule(%{sweep_interval: interval}) when is_integer(interval) and interval > 0 do
    Process.send_after(self(), :sweep, interval)
  end

  defp schedule(_state), do: :ok

  defp merge(a, b) do
    Map.new(a, fn {k, v} -> {k, v + Map.fetch!(b, k)} end)
  end
end
