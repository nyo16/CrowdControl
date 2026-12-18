defmodule CrowdControl.Session.Instrumentation do
  @moduledoc false
  # Session and turn spans, rate limits and control decisions.

  alias CrowdControl.{RateLimit, Result, SdkMcp, Telemetry}
  alias CrowdControl.Session.{Control, Lifecycle}

  def rate_limit(state, frame) do
    {:ok, rate_limit} = RateLimit.from_event(frame)

    Telemetry.execute(
      [:crowd_control, :rate_limit],
      %{system_time: System.system_time()},
      Map.put(meta(state), :rate_limit, rate_limit)
    )
  end

  defp meta(state), do: %{store_key: state.store_key, agent: state.agent, backend: state.backend}

  def session_started(state) do
    now = System.monotonic_time()

    Telemetry.execute(
      [:crowd_control, :session, :start],
      %{system_time: System.system_time(), monotonic_time: now},
      meta(state)
    )

    %{state | started_at: now}
  end

  def session_stopped(%{started_at: nil}, _reason), do: :ok

  def session_stopped(state, reason) do
    now = System.monotonic_time()
    measurements = %{duration: now - state.started_at, monotonic_time: now}

    if Lifecycle.clean_exit?(reason) do
      Telemetry.execute(
        [:crowd_control, :session, :stop],
        measurements,
        Map.merge(meta(state), %{status: state.status, exit_status: state.exit_status})
      )
    else
      Telemetry.execute(
        [:crowd_control, :session, :exception],
        measurements,
        Map.merge(meta(state), %{kind: :exit, reason: reason, stacktrace: []})
      )
    end
  end

  def turn_started(state) do
    now = System.monotonic_time()

    Telemetry.execute(
      [:crowd_control, :turn, :start],
      %{system_time: System.system_time(), monotonic_time: now},
      Map.put(meta(state), :turn, state.prompt_seq)
    )

    case state.turn_span do
      nil -> %{state | turn_span: {now, 0}}
      {started, queued} -> %{state | turn_span: {started, queued + 1}}
    end
  end

  def turn_stopped(state, {:result, subtype, map} = msg, turn_cost) do
    case state.turn_span do
      nil ->
        state

      {started, queued} ->
        now = System.monotonic_time()

        error_kind =
          case Result.classify(msg) do
            {:ok, _map} -> nil
            {:error, %{kind: kind}} -> kind
          end

        # A result that answers several queued prompts closes all their spans.
        turns = Map.get(map, "turns", [map["turn"]])

        Telemetry.execute(
          [:crowd_control, :turn, :stop],
          %{duration: now - started, monotonic_time: now},
          Map.merge(meta(state), %{
            turn: map["turn"],
            turns: turns,
            cost_usd: map["session_cost_usd"],
            turn_cost_usd: turn_cost,
            usage: Result.usage(map),
            subtype: subtype,
            error_kind: error_kind
          })
        )

        %{state | turn_span: next_span(now, queued, length(turns))}
    end
  end

  defp next_span(now, queued, closed) when queued >= closed, do: {now, queued - closed}
  defp next_span(_now, _queued, _closed), do: nil

  # The audit trail for permission decisions: answers are written to stdin and
  # never reach the capture, so this event is the only record of them.
  def decision_event(state, id, %{subtype: "can_use_tool", request: request}, reply, source) do
    Telemetry.execute(
      [:crowd_control, :control, :decision],
      %{system_time: System.system_time()},
      %{
        store_key: state.store_key,
        request_id: id,
        tool_name: request["tool_name"],
        behavior: Control.behavior(reply),
        source: source
      }
    )
  end

  # A refused SDK tool call is a permission decision the CLI never saw.
  def decision_event(state, id, %{subtype: "mcp_message", request: request}, _reply, :gate) do
    {tool, _arguments} = SdkMcp.tool_call(request["message"])

    Telemetry.execute(
      [:crowd_control, :control, :decision],
      %{system_time: System.system_time()},
      %{
        store_key: state.store_key,
        request_id: id,
        tool_name: "mcp__#{request["server_name"]}__#{tool}",
        behavior: :deny,
        source: :gate
      }
    )
  end

  def decision_event(_state, _id, _entry, _reply, _source), do: :ok
end
