defmodule CrowdControl.Backend.FlowControl do
  @moduledoc false

  @default_limit 4 * 1024 * 1024

  def limit(opts) do
    case opts[:max_inflight_bytes] do
      nil -> @default_limit
      bytes -> bytes
    end
  end

  def validate(opts) do
    case limit(opts) do
      bytes when is_integer(bytes) and bytes > 0 -> :ok
      other -> {:error, {:invalid_option, {:max_inflight_bytes, other}}}
    end
  end

  def full?(state), do: state.inflight >= state.max_inflight

  def ack(state, bytes), do: %{state | inflight: max(state.inflight - bytes, 0)}

  # The resume cursor counts bytes handed to Session, not bytes read off the
  # wire (which may include incomplete frames) or acknowledged so far.
  def deliver(state, data) do
    GenServer.cast(state.session, {:stdout_data, data})
    size = byte_size(data)
    %{state | offset: state.offset + size, inflight: state.inflight + size}
  end

  # A slow consumer is not EOF. Wait for the low watermark or actual session
  # death, even if the caller linked to the reader isn't the consumer. Remove
  # the monitor *before* re-opening; recursing under try/after would retain a
  # monitor and a stack frame for every pause over the life of the reader.
  def await_drain(state) do
    ref = Process.monitor(state.session)
    resumed = drain(state, ref)
    Process.demonitor(ref, [:flush])
    resumed
  end

  defp drain(%{parent: parent} = state, ref) do
    receive do
      {:cc_ack, bytes} ->
        state = ack(state, bytes)
        if state.inflight <= div(state.max_inflight, 2), do: state, else: drain(state, ref)

      {:DOWN, ^ref, :process, _pid, _reason} ->
        exit(:normal)

      {:EXIT, ^parent, reason} ->
        exit(reason)

      # Late frames from the cancelled transport are re-read from the cursor.
      _other ->
        drain(state, ref)
    end
  end
end
