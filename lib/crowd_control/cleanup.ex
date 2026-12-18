defmodule CrowdControl.Cleanup do
  @moduledoc false

  require Logger

  alias CrowdControl.{Backend, Store}

  # The caller holds the session key throughout. Write only the identity needed
  # to retry teardown, not a cursor, launch options or a backend error body.
  def run(backend, handle, key, owner) do
    retry(record(backend, handle, key, owner), handle)
  end

  def record(backend, handle, key, owner) do
    Store.build(key: key, owner: owner, backend: backend, handle: Backend.scrub(backend, handle))
  end

  # Keep the stored handle. The inventory matcher can supply fresh credentials
  # in its return value; that handle is for this delete attempt only.
  def retry(record, handle) do
    if not Map.get(record, :cleanup_pending, false) do
      :ok = Store.put(record.key, Map.put(record, :cleanup_pending, true))
    end

    with :ok <- destroy(record.backend, handle, record.key) do
      Store.delete(record.key)
    end
  end

  def destroy(backend, handle, key) do
    case Backend.safe(fn -> backend.destroy(handle) end, {:error, :destroy_exited}) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        Logger.warning("Cleanup failed for #{inspect(backend)} sandbox #{inspect(key)}")
        error
    end
  end
end
