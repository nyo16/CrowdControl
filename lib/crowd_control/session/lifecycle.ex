defmodule CrowdControl.Session.Lifecycle do
  @moduledoc false
  # Backend startup, rollback and handle I/O.
  # Session owns the live handle and decides when to tear it down.

  alias CrowdControl.{Backend, Cleanup, Telemetry}

  # provision -> exec -> start_reader, tearing down whatever was created if a
  # later step fails. Without the destroy/1 on the error paths, a backend that
  # provisions a billed sandbox and then fails to exec would leak it silently.
  def start_backend(backend, opts, executable, args, env, meta) do
    with {:ok, handle} <- provision(backend, opts, meta),
         {:ok, handle} <- exec_or_destroy(backend, handle, executable, args, env, opts),
         {:ok, reader} <- reader_or_destroy(backend, handle, opts) do
      {:ok, handle, reader}
    end
  end

  defp provision(backend, opts, meta) do
    Telemetry.span([:crowd_control, :backend, :provision], meta, fn ->
      result = backend.provision(opts)
      {result, Map.put(meta, :result, if(match?({:ok, _}, result), do: :ok, else: :error))}
    end)
  end

  defp exec_or_destroy(backend, handle, executable, args, env, opts) do
    case backend.exec(handle, executable, args, env) do
      {:ok, handle} -> {:ok, handle}
      {:error, reason} -> destroy_and_return(backend, handle, reason, opts)
    end
  end

  defp reader_or_destroy(backend, handle, opts) do
    case backend.start_reader(handle, self(), Backend.new_cursor()) do
      {:ok, reader} -> {:ok, reader}
      {:error, reason} -> destroy_and_return(backend, handle, reason, opts)
    end
  end

  defp destroy_and_return(backend, handle, reason, opts) do
    if Backend.reattachable?(backend) do
      Cleanup.run(backend, handle, opts[:session_key], opts[:owner])
    else
      Cleanup.destroy(backend, handle, opts[:session_key])
    end

    {:error, reason}
  end

  # Every write to the CLI goes through here, so a failure is always seen.
  @spec write_frame(CrowdControl.Session.t(), iodata()) :: :ok | {:error, term()}
  def write_frame(%{backend_state: nil}, _frame), do: {:error, :closed}
  def write_frame(state, frame), do: state.backend.write(state.backend_state, frame)

  def await_exit(%{backend_state: nil}, _timeout), do: :timeout

  def await_exit(state, timeout), do: state.backend.await_exit(state.backend_state, timeout)

  def clean_exit?(reason) when reason in [:normal, :shutdown], do: true
  def clean_exit?({:shutdown, _detail}), do: true
  def clean_exit?(_reason), do: false
end
