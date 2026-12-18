defmodule CrowdControl.Store.DETS do
  @moduledoc """
  Disk-backed `CrowdControl.Store`. Survives a node restart, adds no dependency.

  Opt in with:

      config :crowd_control, :store,
        {CrowdControl.Store.DETS, path: "/var/lib/crowd_control/sessions.dets"}

  ## Durability

  Every write is followed by `:dets.sync/1`. That is deliberately the slow,
  correct choice: the whole reason this store exists is to survive an ungraceful
  death, and a record still sitting in a DETS buffer when the node is SIGKILLed
  is a leaked container nobody can find. Sessions that write frequently and can
  tolerate loss should use `CrowdControl.Store.ETS` instead.

  ## Scope

  This is a *node-local* durable store, not a distributed one. Two nodes
  pointing at two different DETS files each see only their own sessions — which
  is why sandbox ownership is enforced by label (`CrowdControl.Store.owner_id/0`)
  rather than by store contents. Callers wanting a shared view implement
  `CrowdControl.Store` over Ecto or Redis.
  """

  @behaviour CrowdControl.Store

  use GenServer

  require Logger

  @table :crowd_control_sessions_dets

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = opts[:path] || Application.get_env(:crowd_control, :store_path) || default_path()

    args = [file: to_charlist(path), type: :set, auto_save: 1_000]

    # Direct table users do not pass through this GenServer. Keep the public
    # name unopened until migration finishes, including on a supervisor restart:
    # a concurrent checkpoint must never be overwritten by an older cursor.
    with :ok <- ensure_directory(Path.dirname(path)),
         :ok <- restrict_table(path, :before_open),
         {:ok, private} <- :dets.open_file(make_ref(), args),
         :ok <- restrict_table(path, :after_open),
         :ok <- scrub_existing(private, :dets.first(private)),
         :ok <- :dets.close(private),
         {:ok, @table} <- :dets.open_file(@table, args) do
      Logger.info("CrowdControl.Store.DETS opened at #{path}")
      {:ok, %{path: path}}
    else
      {:error, reason} -> {:stop, {:dets_open_failed, path, reason}}
    end
  end

  defp scrub_existing(_table, :"$end_of_table"), do: :ok

  defp scrub_existing(table, key) do
    next = :dets.next(table, key)
    [{^key, record}] = :dets.lookup(table, key)
    clean = CrowdControl.Store.scrub_record(record)

    # Only replace existing objects; no keys are added or removed during the
    # traversal. Closing this private table flushes the replacements to disk.
    if clean !== record, do: :ok = :dets.insert(table, {key, clean})
    scrub_existing(table, next)
  end

  @impl GenServer
  def terminate(_reason, _state) do
    _ = :dets.close(@table)
    :ok
  end

  @impl CrowdControl.Store
  def put(session_id, record) do
    :ok = :dets.insert(@table, {session_id, record})
    :ok = :dets.sync(@table)
  end

  @impl CrowdControl.Store
  def get(session_id) do
    case :dets.lookup(@table, session_id) do
      [{^session_id, record}] -> {:ok, record}
      _ -> :error
    end
  end

  @impl CrowdControl.Store
  def delete(session_id) do
    :ok = :dets.delete(@table, session_id)
    :ok = :dets.sync(@table)
  end

  @impl CrowdControl.Store
  def all do
    @table
    |> :dets.match_object({:_, :_})
    |> Enum.map(fn {_id, record} -> record end)
  end

  @doc false
  @spec table() :: atom()
  def table, do: @table

  @doc "The default on-disk location when `:path` is not configured."
  @spec default_path() :: Path.t()
  def default_path, do: Path.join(System.tmp_dir!(), "crowd_control_sessions.dets")

  # The parent may be a shared directory (including System.tmp_dir!/0).
  # Restrict only directories this process actually created, not an existing
  # ancestor or one a concurrent creator won the race to make.
  # sobelow_skip ["Traversal.FileModule"]
  defp ensure_directory(dir) do
    case create_directory(dir) do
      {:error, :enoent} ->
        with :ok <- ensure_directory(Path.dirname(dir)), do: create_directory(dir)

      result ->
        result
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp create_directory(dir) do
    case File.mkdir(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, :eexist} -> :ok
      error -> error
    end
  end

  # Restrict an old table before DETS can repair it. Recheck the configured
  # path after opening: the table must now exist and be a regular file.
  # sobelow_skip ["Traversal.FileModule"]
  defp restrict_table(path, phase) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> File.chmod(path, 0o600)
      {:ok, _} -> {:error, :not_regular}
      {:error, :enoent} when phase == :before_open -> :ok
      error -> error
    end
  end
end
