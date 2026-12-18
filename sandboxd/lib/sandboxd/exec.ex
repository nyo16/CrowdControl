defmodule Sandboxd.Exec do
  @moduledoc """
  The one CLI process this sandbox will ever run.

  Spawns it through `NetRunner.Process`, so the zero-zombie shepherd that the
  parent app relies on locally applies inside the sandbox too: if this release
  is killed, the shepherd sees the UDS hang up and reaps the child. Nothing is
  reimplemented here.

  ## One exec per sandbox lifetime

  A second `POST /v1/exec` is a `409`, not a new process. A sandbox is a
  disposable unit bound to one session, its capture file is an append-only byte
  log with offsets the parent app persists, and a second process appending to
  it would interleave two output streams behind one cursor. If you want another
  process, take another sandbox.

  A sibling `.exec` file is created exclusively **before** launching, even
  for a command that never writes stdout. On completion it holds only the
  outcome and byte count. A restart without a complete outcome fails closed:
  the CLI may have run, so its slot is spent and its capture is final.

  ## Env never enters argv

  `ps` works inside the sandbox, and the code running there is model-driven and
  untrusted, so `export KEY=secret` in a command string hands it every
  credential. The sandbox agent instead uses a `0600` file inside a `0700`
  directory, sourced and unlinked by a wrapper shell before it execs the CLI.

  The wrapper passes the executable and its arguments through `"$@"`:

      /bin/sh -c '<scrub> . "$0"; rm -f "$0"; exec "$@"' <env-file> <executable> <args...>

  so nothing but the env values and the scrubbed `PATH` ever needs shell
  quoting, and those are quoted where they are written. `CrowdControl.Backend.Local`
  interpolates escaped argv into the command string instead; that predates
  this module and has the same security property, but this shape has strictly
  less to get wrong.

  ## The release's own environment is scrubbed

  sandboxd is itself a release, so the BEAM's env carries `RELEASE_COOKIE` and
  the other `RELEASE_*` boot variables, `BINDIR`, `ROOTDIR`, `EMU`, `PROGNAME`
  and a `PATH` led by the release's `bin` and `erts-*/bin`. `<scrub>` above
  `unset`s those names and exports a `PATH` without the release entries
  (`release_scrub/1`) before the env file is sourced, so an explicit env value
  can still set a scrubbed name. With an empty env the wrapper still runs and
  no env file is created; `$0` is then a placeholder.

  Env values are never logged. Neither is the env file's content.
  """

  use GenServer

  require Logger

  alias Sandboxd.Capture

  @type status :: %{
          alive: boolean(),
          exit_status: integer() | nil,
          bytes: non_neg_integer(),
          started: boolean(),
          error: String.t() | nil
        }

  # --- Client ---

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start the CLI. Returns `{:error, :already_executed}` on the second call.
  """
  @spec exec(String.t(), [String.t()], map(), non_neg_integer() | nil) :: :ok | {:error, term()}
  def exec(executable, args, env, limit \\ nil)
      when is_binary(executable) and is_list(args) and is_map(env) and
             (is_nil(limit) or (is_integer(limit) and limit >= 0)) do
    GenServer.call(__MODULE__, {:exec, executable, args, env, limit}, 30_000)
  end

  @doc false
  def capture_read_failed, do: GenServer.call(__MODULE__, :capture_read_failed, 10_000)

  @doc "Append `data` to the CLI's stdin."
  @spec write(binary()) :: :ok | {:error, term()}
  def write(data) when is_binary(data) do
    # A full stdin pipe can block indefinitely. Exec must still be able to
    # stop the child on capture failure or shutdown while the write parks.
    case GenServer.call(__MODULE__, :proc) do
      nil -> {:error, :not_started}
      proc -> safe_call(fn -> NetRunner.Process.write(proc, data) end, {:error, :closed})
    end
  end

  @doc "Liveness, exit status, and total captured bytes."
  @spec status() :: status()
  def status, do: GenServer.call(__MODULE__, :status)

  @doc """
  Kill the CLI and finalize the capture.

  Teardown of the *sandbox* is the provider's job, never this process's.
  """
  @spec shutdown() :: :ok
  def shutdown, do: GenServer.call(__MODULE__, :shutdown, 10_000)

  # --- Server ---

  @impl true
  def init(_opts) do
    # Required, not decorative: NetRunner.Process.start_link/2 links to this
    # process and so does the reader, so without trapping exits either one
    # dying takes the only exec supervisor in the sandbox with it — and the
    # capture is never finalized, leaving every streaming client parked.
    Process.flag(:trap_exit, true)
    marker = Capture.path() <> ".exec"
    {started, status, error} = restore(marker, Capture.bytes())
    if started, do: Capture.finalize()

    {:ok,
     %{
       marker: marker,
       proc: nil,
       reader: nil,
       env_dir: nil,
       started: started,
       exit_status: status,
       error: error
     }}
  end

  @impl true
  def handle_call({:exec, _, _, _, _}, _from, %{started: true} = state) do
    {:reply, {:error, :already_executed}, state}
  end

  def handle_call({:exec, executable, args, env, limit}, _from, state) do
    case File.write(state.marker, "running", [:exclusive, :sync]) do
      :ok ->
        launch(%{state | started: true}, executable, args, env, limit)

      {:error, :eexist} ->
        {:reply, {:error, :already_executed}, state}

      {:error, reason} ->
        {:reply, {:error, {:claim_failed, reason}}, state}
    end
  end

  def handle_call(:proc, _from, state), do: {:reply, state.proc, state}

  def handle_call(:capture_read_failed, _from, state) do
    {:reply, :ok, fail(state, "capture_read_failed")}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       # Keep reporting live until stdout is drained, not just until the OS
       # process exits: the last chunk may still be on its way to Capture.
       alive: is_pid(state.proc),
       exit_status: state.exit_status,
       bytes: Capture.bytes(),
       started: state.started,
       error: state.error
     }, state}
  end

  @impl true
  def handle_call(:shutdown, _from, %{proc: nil} = state), do: {:reply, :ok, state}

  def handle_call(:shutdown, _from, state) do
    {:reply, :ok, finish(state, stop_child(state.proc), nil)}
  end

  @impl true
  def handle_info({:reader_result, pid, {:ok, status}}, %{reader: pid} = state) do
    {:noreply, finish(state, status, nil)}
  end

  def handle_info({:reader_result, pid, {:error, error}}, %{reader: pid} = state) do
    {:noreply, fail(state, error)}
  end

  def handle_info({:EXIT, pid, _reason}, %{reader: pid} = state) do
    {:noreply, fail(state, "reader_failed")}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    # Leave the running marker intact: interruption is not a clean exit.
    stop_child(state.proc)
    cleanup_env_dir(state.env_dir)
  end

  # --- Private ---

  defp restore(marker, bytes) do
    case File.read(marker) do
      {:error, :enoent} when bytes == 0 ->
        {false, nil, nil}

      {:ok, contents} ->
        case Jason.decode(contents) do
          {:ok, %{"bytes" => ^bytes, "exit_status" => status, "error" => error}}
          when (is_nil(status) or is_integer(status)) and (is_nil(error) or is_binary(error)) ->
            {true, status, error}

          _ ->
            {true, nil, "execution_interrupted"}
        end

      # Includes nonempty captures from a pre-marker release.
      {:error, _} ->
        {true, nil, "execution_interrupted"}
    end
  end

  defp launch(state, executable, args, env, limit) do
    scrub = release_scrub(System.get_env())
    {cmd, cmd_args, env_dir} = wrap_with_env(executable, args, env, scrub)

    case NetRunner.Process.start_link(cmd, cmd_args) do
      {:ok, proc} ->
        parent = self()
        reader = spawn_link(fn -> send(parent, {:reader_result, self(), read(proc, limit)}) end)
        Logger.info("exec started: #{executable} (#{length(args)} args)")
        {:reply, :ok, %{state | proc: proc, reader: reader, env_dir: env_dir}}

      {:error, reason} ->
        cleanup_env_dir(env_dir)
        {:reply, {:error, reason}, finish(state, nil, "exec_failed")}
    end
  end

  defp read(proc, remaining) do
    case NetRunner.Process.read(proc) do
      {:ok, data} ->
        count = if is_nil(remaining), do: byte_size(data), else: min(byte_size(data), remaining)

        case Capture.append(binary_part(data, 0, count)) do
          :ok when count < byte_size(data) -> {:error, "stream_too_large"}
          :ok -> read(proc, remaining && remaining - count)
          {:error, _} -> {:error, "capture_write_failed"}
        end

      :eof ->
        NetRunner.Process.await_exit(proc)

      {:error, _} ->
        {:error, "reader_failed"}
    end
  end

  defp fail(state, error) do
    stop_child(state.proc)
    finish(state, nil, error)
  end

  defp finish(state, status, error) do
    cleanup_env_dir(state.env_dir)
    Capture.finalize()
    result = Jason.encode!(%{bytes: Capture.bytes(), exit_status: status, error: error})

    # Never unlink the claim. A torn write leaves an invalid record which
    # restore/2 treats as interrupted, never as permission for a second exec.
    {status, error} =
      case File.write(state.marker, result, [:sync]) do
        :ok -> {status, error}
        {:error, _} -> {nil, error || "outcome_write_failed"}
      end

    %{state | proc: nil, reader: nil, env_dir: nil, exit_status: status, error: error}
  end

  defp stop_child(nil), do: nil

  defp stop_child(proc) do
    _ = safe_call(fn -> NetRunner.Process.kill(proc, :sigterm) end, :ok)

    case safe_call(fn -> NetRunner.Process.await_exit(proc, 2_000) end, :timeout) do
      {:ok, status} ->
        status

      _ ->
        _ = safe_call(fn -> NetRunner.Process.kill(proc, :sigkill) end, :ok)
        _ = safe_call(fn -> NetRunner.Process.await_exit(proc, 2_000) end, :timeout)
        nil
    end
  end

  # The fixed names a release's boot script exports besides `RELEASE_*`.
  @release_boot_vars ~w(BINDIR ROOTDIR EMU PROGNAME)

  # keep in sync with CrowdControl.Backend.Shell.release_scrub/1 in the parent
  # app (lib/crowd_control/backend/shell.ex). Duplicated rather than shared for
  # the same reason as single_quote/1: this release cannot depend on it. Both
  # copies are pinned by the same cases in their own test suites.
  @doc false
  @spec release_scrub(%{optional(String.t()) => String.t()}) ::
          {[String.t()], String.t() | nil}
  def release_scrub(env) when is_map(env) do
    unset =
      env
      |> Map.keys()
      |> Enum.filter(&(release_var?(&1) and shell_name?(&1)))
      |> Enum.sort()

    {unset, release_free_path(env)}
  end

  defp release_var?(name),
    do: String.starts_with?(name, "RELEASE_") or name in @release_boot_vars

  defp shell_name?(name), do: name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  defp release_free_path(%{"RELEASE_ROOT" => root, "PATH" => path})
       when root not in ["", "/"] do
    prefix = String.trim_trailing(root, "/") <> "/"

    path
    |> String.split(":")
    |> Enum.reject(&release_bin?(&1, prefix))
    |> Enum.join(":")
  end

  defp release_free_path(_env), do: nil

  defp release_bin?(entry, prefix) do
    entry = String.trim_trailing(entry, "/")

    String.starts_with?(entry, prefix) and
      String.replace_prefix(entry, prefix, "") =~ ~r{\A(bin|erts-[^/]+/bin)\z}
  end

  defp wrap_with_env(executable, args, env, {[], nil}) when map_size(env) == 0 do
    {executable, args, nil}
  end

  defp wrap_with_env(executable, args, env, scrub) when map_size(env) == 0 do
    # No env file: $0 is a placeholder and only the scrub runs.
    {"/bin/sh", ["-c", scrub_prefix(scrub) <> ~s|exec "$@"|, "sandboxd-exec", executable | args],
     nil}
  end

  defp wrap_with_env(executable, args, env, scrub) do
    {dir, file} = write_env_file(env)

    # $0 is the env file; $@ is the executable and its arguments, so neither
    # needs quoting here and neither can be reinterpreted by the shell.
    script = scrub_prefix(scrub) <> ~s|. "$0"; rm -f "$0"; exec "$@"|
    {"/bin/sh", ["-c", script, file, executable | args], dir}
  end

  # `release_scrub/1` only returns names that are valid shell identifiers, so
  # they are safe unquoted; the PATH is single-quoted.
  defp scrub_prefix({unset, path}) do
    unset_cmd = if unset == [], do: "", else: "unset #{Enum.join(unset, " ")}; "
    path_cmd = if path, do: "PATH=#{single_quote(path)}; export PATH; ", else: ""
    unset_cmd <> path_cmd
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write_env_file(env) do
    random = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    dir = Path.join(System.tmp_dir!(), "sandboxd_env_#{random}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    path = Path.join(dir, "env.sh")
    content = Enum.map_join(env, "\n", fn {k, v} -> "export #{k}=#{single_quote(v)}" end)

    File.write!(path, content <> "\n")
    File.chmod!(path, 0o600)
    {dir, path}
  end

  # Single-quoting is the only POSIX shell quoting with no escapes inside it, so
  # the only case to handle is a literal quote: close, emit an escaped quote,
  # reopen. This must stay behaviourally identical to
  # `CrowdControl.Backend.Shell.escape/1` in the parent app. It is duplicated
  # rather than shared because this release deliberately cannot depend on it.
  defp single_quote(value) do
    "'" <> String.replace(to_string(value), "'", "'\\''") <> "'"
  end

  defp cleanup_env_dir(nil), do: :ok

  # sobelow_skip ["Traversal.FileModule"]
  defp cleanup_env_dir(dir) do
    _ = File.rm_rf(dir)
    :ok
  end

  # NetRunner's API is GenServer.call-based, so a dead or stale process raises
  # an :exit, never an :error. Catching only :exit is deliberate: a rescue here
  # would swallow genuine bugs and report them as "sandbox unavailable".
  defp safe_call(fun, default) do
    fun.()
  catch
    :exit, _ -> default
  end
end
