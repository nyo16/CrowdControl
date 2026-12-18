defmodule CrowdControl.Backend.Local do
  @moduledoc """
  Runs the CLI as a local subprocess via `NetRunner`.

  The reader stops pulling from stdout at `:max_inflight_bytes` (default
  4 MiB) until the session has processed at least half the outstanding
  output. The pipe then applies backpressure to the CLI itself.

  ## Local credential handoff

  When environment overrides are needed, a noninteractive shell reads a
  bootstrap command from a pipe. Values are quoted for that shell, never
  written to a staging file or passed in argv. The shell acknowledges the
  bootstrap before any CLI input is sent, then replaces itself with the CLI.
  As with any environment injection, the CLI and processes privileged to
  inspect its environment can read those values.

  ## A release's environment is not inherited

  NetRunner has no `:env` option, so the CLI inherits the BEAM's full OS
  environment. Inside a `mix release` that includes `RELEASE_COOKIE` (the
  distribution cookie), the other `RELEASE_*` boot variables, `BINDIR`,
  `ROOTDIR`, `EMU`, `PROGNAME`, and a `PATH` led by the release's `bin` and
  `erts-*/bin`. When scrubbing is needed the wrapper runs even with an empty
  env. It first `unset`s those names and exports a `PATH` without the
  release entries (see `CrowdControl.Backend.Shell.release_scrub/1`); only
  then are explicit `:env` entries applied, so they can set a scrubbed name.
  Pass `release_env: :inherit` to opt out of scrubbing the release environment.

  ## No reattach

  A local subprocess dies with the VM that spawned it, so there is nothing to
  reattach to: `list_live/1` returns `{:ok, []}` and `reattach/2` returns
  `{:error, :not_supported}`. `CrowdControl.Session` consequently skips all
  `CrowdControl.Store` writes for this backend — see
  `CrowdControl.Backend.reattachable?/1`.
  """

  @behaviour CrowdControl.Backend

  alias CrowdControl.Backend
  alias CrowdControl.Backend.FlowControl
  alias CrowdControl.Backend.Shell

  # Short, non-destructive probe used to reap a subprocess that has already
  # exited. NetRunner answers immediately in that case; killing first would
  # leave it waiting on an exit it has already delivered.
  @reap_probe_timeout 50
  @kill_wait_timeout 1_000

  defstruct [:proc, release_env: :scrub, max_inflight_bytes: FlowControl.limit([])]

  @type t :: %__MODULE__{
          proc: pid() | nil,
          release_env: :scrub | :inherit,
          max_inflight_bytes: pos_integer()
        }

  @impl true
  @doc false
  @spec reattachable?() :: false
  def reattachable?, do: false

  @impl true
  def provision(opts) do
    with :ok <- FlowControl.validate(opts) do
      case Keyword.get(opts, :release_env, :scrub) do
        mode when mode in [:scrub, :inherit] ->
          {:ok, %__MODULE__{release_env: mode, max_inflight_bytes: FlowControl.limit(opts)}}

        other ->
          {:error, {:invalid_option, {:release_env, other}}}
      end
    end
  end

  @impl true
  def exec(%__MODULE__{} = handle, executable, args, env) do
    {cmd, argv, bootstrap} = command(executable, args, env, release_scrub(handle.release_env))

    # The caller owns the linked NetRunner process throughout the handoff.
    with {:ok, proc} <- NetRunner.Process.start_link(cmd, argv) do
      finish_exec(handle, proc, bootstrap)
    end
  end

  defp finish_exec(handle, proc, bootstrap) do
    case Backend.safe(fn -> handoff(proc, bootstrap) end, {:error, :env_handoff_failed}) do
      :ok ->
        {:ok, %{handle | proc: proc}}

      {:error, _} = error ->
        shutdown_process(proc)
        error
    end
  end

  @impl true
  def reader_acks?, do: true

  @impl true
  def start_reader(%__MODULE__{proc: proc} = handle, session_pid, _cursor) when is_pid(proc) do
    state = %{
      proc: proc,
      session: session_pid,
      parent: self(),
      max_inflight: handle.max_inflight_bytes,
      inflight: 0
    }

    {:ok, spawn_link(fn -> reader_loop(state) end)}
  end

  def start_reader(%__MODULE__{}, _session_pid, _cursor), do: {:error, :not_started}

  @impl true
  def write(%__MODULE__{proc: proc}, data) when is_pid(proc) do
    bytes = IO.iodata_to_binary(data)
    Backend.safe(fn -> NetRunner.Process.write(proc, bytes) end, {:error, :process_exited})
  end

  def write(%__MODULE__{}, _data), do: {:error, :not_started}

  @impl true
  def await_exit(%__MODULE__{proc: proc}, timeout), do: safe_await_exit(proc, timeout)

  @impl true
  def alive?(%__MODULE__{proc: proc}) when is_pid(proc), do: safe_alive?(proc)
  def alive?(%__MODULE__{}), do: false

  @impl true
  def destroy(%__MODULE__{proc: proc}), do: shutdown_process(proc)

  @impl true
  def list_live(_opts), do: {:ok, []}

  @impl true
  def reattach(%__MODULE__{}, _cursor), do: {:error, :not_supported}

  # --- Private ---

  # A blocking pipe read only slows the producer when we stop issuing reads.
  # Consume queued acks between calls too, not only at the high watermark.
  defp reader_loop(state) do
    receive do
      {:cc_ack, bytes} -> reader_loop(FlowControl.ack(state, bytes))
    after
      0 -> read_stdout(state)
    end
  end

  defp read_stdout(%{proc: proc, session: session_pid} = state) do
    size = min(65_535, state.max_inflight - state.inflight)

    case Backend.safe(fn -> NetRunner.Process.read(proc, size) end, :eof) do
      {:ok, data} ->
        GenServer.cast(session_pid, {:stdout_data, data})
        state = %{state | inflight: state.inflight + byte_size(data)}
        state = if FlowControl.full?(state), do: FlowControl.await_drain(state), else: state
        reader_loop(state)

      # NetRunner wakes a parked read with :process_exited if the shepherd's
      # exit arrives before pipe readiness. The pipe can still hold the result.
      {:error, :process_exited} ->
        reader_loop(state)

      :eof ->
        GenServer.cast(session_pid, :eof)

      {:error, _} ->
        GenServer.cast(session_pid, :eof)
    end
  end

  defp release_scrub(:inherit), do: {[], nil}
  defp release_scrub(:scrub), do: Shell.release_scrub(System.get_env())

  defp command(executable, args, env, {[], nil}) when map_size(env) == 0,
    do: {executable, args, nil}

  defp command(executable, args, env, scrub) when map_size(env) == 0 do
    script = scrub_prefix(scrub) <> ~s(exec "$@")
    {"/bin/sh", ["-c", script, "sh", executable | args], nil}
  end

  defp command(executable, args, env, scrub) do
    exports = Enum.map(env, fn {k, v} -> [" ", Shell.escape(k <> "=" <> v)] end)

    # Parse the entire compound command before acknowledging. Even on exec
    # failure, exit rather than returning to a shell that reads CLI prompts.
    script = [
      "{ ",
      scrub_prefix(scrub),
      "export",
      exports,
      ~s/ && printf . && exec "$@"; exit 1; }\n/
    ]

    {"/bin/sh", ["-s", "--", executable | args], IO.iodata_to_binary(script)}
  end

  defp handoff(_proc, nil), do: :ok

  defp handoff(proc, script) do
    # Never let shell input buffering read ahead into the first prompt, or a
    # coalesced stdout read consume the CLI's first byte along with the ack.
    with :ok <- write_bootstrap(proc, script),
         {:ok, "."} <- NetRunner.Process.read(proc, 1) do
      :ok
    else
      _ -> {:error, :env_handoff_failed}
    end
  end

  # POSIX pipes guarantee atomic writes up to 512 bytes on all supported
  # hosts. Keep each retry under backpressure a whole write, never a prefix.
  defp write_bootstrap(proc, <<chunk::binary-size(512), rest::binary>>) do
    with :ok <- NetRunner.Process.write(proc, chunk), do: write_bootstrap(proc, rest)
  end

  defp write_bootstrap(_proc, <<>>), do: :ok
  defp write_bootstrap(proc, tail), do: NetRunner.Process.write(proc, tail)

  # `Shell.release_scrub/1` only returns names that are valid shell
  # identifiers, so they are safe to interpolate unquoted.
  defp scrub_prefix({unset, path}) do
    unset_cmd = if unset == [], do: "", else: "unset #{Enum.join(unset, " ")}; "
    path_cmd = if path, do: "PATH=#{Shell.escape(path)}; export PATH; ", else: ""
    unset_cmd <> path_cmd
  end

  # Idempotent by construction: for an already-exited subprocess the reap probe
  # returns immediately, so a second destroy/1 costs one cheap call and skips
  # the escalation entirely. That is what makes calling destroy/1 from both
  # handle_cast(:eof, _) and terminate/2 safe.
  defp shutdown_process(nil), do: :ok

  defp shutdown_process(proc) do
    # Reap before killing. If the subprocess is already gone this returns
    # immediately; going straight to kill/2 would leave NetRunner blocked on an
    # exit it has already reported, costing the full timeout twice over.
    case safe_await_exit(proc, @reap_probe_timeout) do
      {:ok, _} -> :ok
      _ -> escalate_kill(proc)
    end

    # The OS exit alone does not stop NetRunner's GenServer or close its FDs.
    Backend.safe(fn -> GenServer.stop(proc, :normal) end, :ok)
  end

  defp escalate_kill(proc) do
    if safe_alive?(proc) do
      _ = safe_kill(proc, :sigterm)

      case safe_await_exit(proc, @kill_wait_timeout) do
        {:ok, _} ->
          :ok

        _ ->
          _ = safe_kill(proc, :sigkill)
          _ = safe_await_exit(proc, @kill_wait_timeout)
          :ok
      end
    end

    :ok
  end

  # See `CrowdControl.Backend.safe/2` for why these catch `:exit` and nothing
  # else. NetRunner has no remote failure shapes to normalize, so the local
  # backend needs no normalization beyond the exit catch.
  defp safe_await_exit(nil, _timeout), do: :timeout

  defp safe_await_exit(proc, timeout) do
    Backend.safe(fn -> NetRunner.Process.await_exit(proc, timeout) end, :timeout)
  end

  defp safe_alive?(proc) do
    Backend.safe(fn -> NetRunner.Process.alive?(proc) end, false)
  end

  defp safe_kill(proc, signal) do
    Backend.safe(fn -> NetRunner.Process.kill(proc, signal) end, :ok)
  end
end
