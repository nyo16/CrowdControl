defmodule CrowdControl.Session.Collectors do
  @moduledoc false

  # One alias per synchronous wait, not per PID: a caller can already be a
  # public subscriber, and can even nest another wait inside a retry policy.
  # Monitor before asking for replay, so neither an already-dead session nor
  # one lost between replay and its result can strand the wait.
  def with_sessions(sessions, fun) do
    tag = :erlang.alias()

    monitors =
      for pid <- Enum.uniq(sessions) do
        ref = Process.monitor(pid, tag: tag)
        GenServer.cast(pid, {:collect, self(), tag})
        {pid, ref}
      end

    try do
      fun.(tag)
    after
      # Deactivate delivery first: even a session still processing the
      # subscription cannot leave a late replay in the caller's mailbox.
      :erlang.unalias(tag)

      Enum.each(monitors, fn {pid, ref} ->
        Process.demonitor(ref, [:flush])
        GenServer.cast(pid, {:uncollect, tag})
      end)

      flush(tag)
    end
  end

  defp flush(tag) do
    receive do
      {^tag, _pid, _msg} -> flush(tag)
    after
      0 -> :ok
    end
  end

  # In the session, snapshot the turn and replay in the same mailbox step as
  # registration. The turn always arrives before this session's first result.
  def subscribe(state, pid, tag) do
    ref = Process.monitor(pid, tag: {:collector_down, tag})
    send(tag, {tag, self(), {:turn, state.prompt_seq}})

    if state.history.evicted_result, do: deliver(tag, state.history.evicted_result)
    :queue.fold(fn msg, _ -> deliver(tag, msg) end, :ok, state.history.messages)
    if match?({:error, _}, state.cleanup_result), do: deliver(tag, {:error, :cleanup_failed})
    if state.cleanup_result, do: deliver(tag, {:exit, state.exit_status})

    %{state | collectors: Map.put(state.collectors, tag, ref)}
  end

  def unsubscribe(state, tag) do
    {ref, collectors} = Map.pop(state.collectors, tag)
    if ref, do: Process.demonitor(ref, [:flush])
    %{state | collectors: collectors}
  end

  def broadcast(collectors, msg) do
    Enum.each(collectors, fn {tag, _ref} -> deliver(tag, msg) end)
  end

  # No assistant output or control traffic in a synchronous wait, even with
  # a large history or a CLI that continuously streams non-result frames.
  defp deliver(tag, {:result, _, _} = msg), do: send(tag, {tag, self(), msg})

  defp deliver(tag, {kind, _} = msg) when kind in [:rate_limit, :exit, :error, :timeout],
    do: send(tag, {tag, self(), msg})

  defp deliver(_tag, _msg), do: :ok
end
