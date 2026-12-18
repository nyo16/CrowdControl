defmodule CrowdControl.Session.Outbound do
  @moduledoc false
  # Handshakes and host-originated requests: correlate replies with their
  # callers, including the session's own requests on startup and reattach.

  require Logger

  alias CrowdControl.{Agent, Protocol}
  alias CrowdControl.Session.{Control, Deadlines, Lifecycle, Recovery}

  # How long a reattached session waits for its `initialize` reply before it
  # falls back to the permission requests it persisted.
  @reattach_reply_timeout 60_000

  # Handshake frames the CLI needs before it will behave (omp's `get_state`,
  # which is what makes a session id observable). Written before the initial
  # prompt so the id lands first, exactly where Claude Code emits its own
  # system/init.
  @spec write_init_frames(CrowdControl.Session.t()) ::
          {:ok, CrowdControl.Session.t()} | {:error, term()}
  def write_init_frames(state) do
    state.agent.init_frames(state.agent_opts)
    |> Enum.reduce_while({:ok, state}, fn frame, {:ok, acc} ->
      case Lifecycle.write_frame(acc, frame) do
        :ok -> {:cont, {:ok, track_init_frame(acc, frame)}}
        {:error, reason} -> {:halt, {:error, {:handshake_failed, reason}}}
      end
    end)
  end

  # `mode` is the mode a `set_permission_mode` asks for; once the CLI accepts
  # it, the SDK tool gate follows (bypassPermissions pre-approves every tool).
  def track(state, id, from, timeout, mode \\ nil) do
    timer =
      if is_integer(timeout), do: :erlang.start_timer(timeout, self(), {:control_timeout, id})

    outbound = Map.put(state.control.outbound, id, %{from: from, timer: timer, mode: mode})
    Control.put(state, %{state.control | outbound: outbound})
  end

  def requested_mode(%{"subtype" => "set_permission_mode", "mode" => mode}) when is_binary(mode),
    do: mode

  def requested_mode(_request), do: nil

  # The wire form of a host request, for the ones only the session can build
  # (a turn's uuid needs the store key) or must refuse (the CLI rejects a
  # reconnect of an SDK server, which has no connection to restart).
  def wire_request(state, {:rewind_files, turn, dry_run}) do
    if turn in 1..state.prompt_seq//1 do
      {:ok,
       %{
         "subtype" => "rewind_files",
         "user_message_id" => Protocol.prompt_uuid(state.store_key, turn),
         "dryRun" => dry_run
       }}
    else
      {:error, :unknown_turn}
    end
  end

  def wire_request(state, %{"subtype" => "mcp_reconnect", "serverName" => name} = request) do
    if Map.has_key?(state.control.sdk_servers, name),
      do: {:error, :sdk_server},
      else: {:ok, request}
  end

  def wire_request(_state, request), do: {:ok, request}

  # Registers a written handshake frame's request id, so its reply is consumed
  # (and a rejection logged) rather than dropped unread.
  defp track_init_frame(state, frame) do
    case Agent.handshake_id(state.agent, frame) do
      nil -> state
      id -> track(state, id, :init, :infinity)
    end
  end

  def receive_response(state, id, result, envelope) do
    case Map.pop(state.control.outbound, id) do
      # Not ours, or answered after we stopped waiting.
      {nil, _outbound} ->
        state

      {%{from: from, timer: timer} = sent, outbound} ->
        Deadlines.cancel_timer(timer)
        control = %{state.control | outbound: outbound}

        control =
          if match?({:ok, _}, result), do: Control.set_mode(control, sent.mode), else: control

        route_response(Control.put(state, control), from, result, envelope)
    end
  end

  defp route_response(state, :init, {:error, message}, _envelope) do
    Logger.warning("CLI rejected initialize: #{message}")
    state
  end

  defp route_response(state, :init, _result, _envelope), do: state

  defp route_response(state, :reattach, result, envelope),
    do: Recovery.reconcile(state, result, envelope)

  defp route_response(state, from, result, _envelope) do
    GenServer.reply(from, result)
    state
  end

  def timeout(state, id) do
    {%{from: from}, outbound} = Map.pop(state.control.outbound, id)
    state = Control.put(state, %{state.control | outbound: outbound})

    case from do
      :reattach ->
        Logger.warning("No reply to initialize after reattach; using the persisted requests")
        Recovery.finish_reconcile(state)

      :init ->
        state

      from ->
        GenServer.reply(from, {:error, :timeout})
        state
    end
  end

  # `initialize` again, with the same hook ids and SDK servers. Its reply lists
  # the permission requests the CLI is still waiting on.
  def write_reattach_frames(state) do
    state.agent
    |> Agent.reattach_frames(state.agent_opts)
    |> Enum.reduce(state, &write_reattach_frame/2)
  end

  # A control request among them is awaited: until its reply arrives,
  # permission requests are not dispatched (see Recovery.reconcile/3).
  defp write_reattach_frame(frame, state) do
    with :ok <- Lifecycle.write_frame(state, frame),
         id when is_binary(id) <- Agent.handshake_id(state.agent, frame) do
      timeout = Keyword.get(state.opts, :reattach_reply_timeout, @reattach_reply_timeout)
      state = track(state, id, :reattach, timeout)
      Control.put(state, %{state.control | reconciling: true})
    else
      nil ->
        state

      {:error, reason} ->
        Logger.warning("Session could not write reattach frame: #{inspect(reason)}")
        state
    end
  end
end
