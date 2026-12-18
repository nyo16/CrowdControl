defmodule CrowdControl.Session.Output do
  @moduledoc false
  # Advance the cursor and interpret complete lines in wire order. Session
  # commits the whole chunk before acknowledging it or dispatching callbacks.

  require Logger

  alias CrowdControl.{Agent, Protocol}

  alias CrowdControl.Session.{
    Callbacks,
    Cost,
    Deadlines,
    History,
    Instrumentation,
    Outbound,
    Turns
  }

  @spec consume(CrowdControl.Session.t(), binary()) ::
          CrowdControl.Session.t() | {:error, :line_too_large | :stream_too_large}
  def consume(state, data) do
    buffer = state.buffer <> data
    {lines, remainder} = Protocol.split_lines(buffer)

    cond do
      byte_size(remainder) > state.max_line_bytes ->
        {:error, :line_too_large}

      exceeds_stream_cap?(state, byte_size(data)) ->
        {:error, :stream_too_large}

      true ->
        # Where the first complete line starts in the CLI's output: the partial
        # line carried over sits at the end of every byte delivered so far. A
        # control request is keyed by this offset, which is the same however
        # the bytes were chunked -- so a replayed request is recognisable.
        line_offset = state.byte_offset - byte_size(state.buffer)

        # Both halves of the cursor advance here, in one clause. `byte_offset`
        # counts every byte the reader has delivered; `buffer` is the partial line
        # among them that has not been consumed yet. Reattach reads from the
        # offset and prepends the buffer, so a line split across a crash rejoins
        # exactly -- which only holds if these two can never disagree.
        state = %{
          state
          | buffer: remainder,
            byte_offset: state.byte_offset + byte_size(data)
        }

        # Any bytes are a sign of life, keep_alive included, which
        # consume_lines/3 drops before anything else would see it.
        state
        |> Deadlines.reset_idle()
        |> consume_lines(lines, line_offset)
    end
  end

  # A remote sandbox writes its output to a file that grows without bound. The
  # cap destroys the sandbox rather than rotating the file: rotation would
  # invalidate every persisted byte offset and silently corrupt resume, which is
  # the precise failure the offset cursor exists to prevent. `nil` = unbounded.
  defp exceeds_stream_cap?(%{max_stream_bytes: nil}, _added), do: false

  defp exceeds_stream_cap?(state, added) do
    state.byte_offset + added > state.max_stream_bytes
  end

  defp consume_lines(state, lines, offset) do
    {state, _offset} =
      Enum.reduce_while(lines, {state, offset}, fn line, {acc, at} ->
        acc = if line == "", do: acc, else: handle_message(acc, acc.agent.decode_line(line), at)

        if acc.fatal,
          do: {:halt, {acc, at}},
          else: {:cont, {acc, at + byte_size(line) + 1}}
      end)

    state
  end

  # Control frames first: none of them is history a subscriber replays.
  defp handle_message(
         %{control: %{capable?: true}} = state,
         {:control_request, id, subtype, request},
         offset
       ),
       do: Callbacks.receive_request(state, id, subtype, request, offset)

  defp handle_message(state, {:control_response, id, result, envelope}, _offset),
    do: Outbound.receive_response(state, id, result, envelope)

  defp handle_message(state, {:control_cancel, id}, _offset),
    do: Callbacks.cancel_request(state, id)

  # "receivers must ignore it": accumulating heartbeats would fill
  # :max_messages during a long-held control request.
  defp handle_message(state, :keep_alive, _offset), do: state

  # Claude Code reports each uuid-carrying prompt's progress (queued, started,
  # ...). The session sends every prompt with a uuid, so passing these on would
  # add frames to every subscriber and to `:max_messages` that no caller asked
  # for; the result is what ends a turn.
  defp handle_message(state, {:command_lifecycle, _frame}, _offset), do: state

  defp handle_message(state, message, _offset), do: handle_message(state, message)

  defp handle_message(state, {:invalid_json, raw}) do
    Logger.debug("Session received non-JSON line: #{inspect(String.slice(raw, 0, 200))}")
    state
  end

  defp handle_message(state, {:system_init, %{"session_id" => sid} = frame} = msg) do
    case Agent.check_version(state.agent, {:init, frame}, state.agent_opts) do
      :ok ->
        state = History.accumulate(%{state | session_id: sid, status: :running}, msg)
        History.broadcast(state, msg)
        state

      {:error, reason} ->
        %{state | fatal: reason}
    end
  end

  # Every result carries the turn it belongs to. `subscribe/1` replays history,
  # so without this a collector attaching during turn 2 matches turn 1's
  # replayed result and returns stale data instantly. The turn is the prompt
  # whose uuid the CLI echoed; without an echo it is `prompt_seq`, the newest
  # prompt written.
  defp handle_message(state, {:result, subtype, map}) do
    {state, map} = Turns.attribute(state, map)
    {cost, map, turn_cost} = Cost.record(state.cost, Agent.cost_mode(state.agent), map)
    msg = {:result, subtype, map}

    state =
      %{state | cost: cost}
      |> Deadlines.clear_grace()
      |> Turns.end_turn()
      |> Instrumentation.turn_stopped(msg, turn_cost)

    state = History.accumulate(%{state | status: :completed}, msg)
    History.broadcast(state, msg)
    state
  end

  defp handle_message(state, {:rate_limit, frame} = msg) do
    Instrumentation.rate_limit(state, frame)
    state = History.accumulate(state, msg)
    History.broadcast(state, msg)
    state
  end

  defp handle_message(state, msg) do
    state = History.accumulate(state, msg)
    History.broadcast(state, msg)
    state
  end
end
