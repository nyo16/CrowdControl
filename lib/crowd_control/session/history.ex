defmodule CrowdControl.Session.History do
  @moduledoc false
  # Bounded message retention and delivery to live and late subscribers.

  alias CrowdControl.Session.{Collectors, Control}

  def accumulate(%{max_messages: 0} = state, msg), do: remember_evicted(state, msg)

  def accumulate(%{history: %{count: count} = history, max_messages: count} = state, msg) do
    {{:value, dropped}, messages} = :queue.out(history.messages)
    history = %{history | messages: :queue.in(msg, messages)}
    remember_evicted(%{state | history: history}, dropped)
  end

  def accumulate(%{history: history} = state, msg) do
    history = %{history | messages: :queue.in(msg, history.messages), count: history.count + 1}
    %{state | history: history}
  end

  defp remember_evicted(
         %{prompt_seq: turn, history: %{evicted_result: nil} = history} = state,
         {:result, _, %{"turn" => turn}} = msg
       ),
       do: %{state | history: %{history | evicted_result: msg}}

  defp remember_evicted(state, _msg), do: state

  def broadcast(state, message) do
    Enum.each(state.subscribers, fn {pid, _ref} ->
      send(pid, {:crowd_control, self(), message})
    end)

    Collectors.broadcast(state.collectors, message)
  end

  # Broadcasts are fire-and-forget, so a subscriber that attaches after the CLI
  # has already produced output would never see it -- and a caller waiting on a
  # `{:result, _, _}` that was emitted a moment too early would block until its
  # own deadline. Replaying the accumulated history (and the exit, if it has
  # already happened) makes subscribe/1 safe to call at any point in the
  # session's life. Deferred control requests are replayed too: after a
  # reattach they are the only way a new subscriber learns of them.
  def replay(state, pid) do
    state.history.messages
    |> :queue.to_list()
    |> Enum.each(&send(pid, {:crowd_control, self(), &1}))

    for {{id, _offset}, %{status: :deferred} = entry} <- Control.ordered(state.control) do
      send(pid, {:crowd_control, self(), {:control_request, id, entry.subtype, entry.request}})
    end

    if match?({:error, _}, state.cleanup_result) do
      send(pid, {:crowd_control, self(), {:error, :cleanup_failed}})
    end

    if state.cleanup_result do
      send(pid, {:crowd_control, self(), {:exit, state.exit_status}})
    end

    :ok
  end
end
