defmodule CrowdControl.Session.Callbacks do
  @moduledoc false
  # Receive, dispatch and answer CLI requests. Only the existing supervised
  # callback tasks run outside the session process.

  require Logger

  alias CrowdControl.SdkMcp
  alias CrowdControl.Session.{Control, Deadlines, History, Instrumentation, Lifecycle}

  def receive_request(state, id, subtype, request, offset) do
    control = state.control

    cond do
      # The same line replayed from the capture, or a duplicate delivery of a
      # request still in flight (the ids are unique among in-flight requests).
      Map.has_key?(control.pending, {id, offset}) or Control.find(control, id) ->
        Logger.debug("Session ignored a repeated control request #{id}")
        state

      map_size(control.pending) >= control.max_pending ->
        refuse_over_cap(state, id, %{subtype: subtype, request: request, status: :received})

      true ->
        add_request(state, {id, offset}, subtype, request)
    end
  end

  # The capture is writable from inside the sandbox, so requests can be forged
  # in bulk; past the cap they are answered at once and never persisted, which
  # bounds both memory and Store writes.
  defp refuse_over_cap(state, id, entry) do
    reply = Control.failure(entry, "too many pending control requests")

    case encode_reply(state, id, reply) do
      {:ok, frame} -> write_reply(state, id, entry, frame)
      :error -> :ok
    end

    Instrumentation.decision_event(state, id, entry, reply, :cap)

    if state.control.cap_logged_turn == state.prompt_seq do
      state
    else
      Logger.warning(
        "Session has #{state.control.max_pending} control requests pending " <>
          "(max_pending_control); refusing more this turn"
      )

      Control.put(state, %{state.control | cap_logged_turn: state.prompt_seq})
    end
  end

  def add_request(state, key, subtype, request) do
    entry = %{subtype: subtype, request: request, status: :received}
    Control.put(state, %{state.control | pending: Map.put(state.control.pending, key, entry)})
  end

  def dispatch_received(state) do
    Enum.reduce(Control.dispatchable(state.control), state, fn {key, entry}, acc ->
      dispatch(acc, key, entry)
    end)
  end

  defp dispatch(state, key, %{subtype: "can_use_tool"} = entry) do
    case state.control.can_use_tool do
      nil -> answer(state, key, unsupported(entry), :callback)
      callback -> state |> start_callback(key, entry, callback) |> arm_permission_timer(key)
    end
  end

  defp dispatch(state, key, %{subtype: "hook_callback"} = entry) do
    callback_id = entry.request["callback_id"]

    case Map.fetch(state.control.hooks, callback_id) do
      {:ok, callback} ->
        start_callback(state, key, entry, callback)

      :error ->
        reply = {:response, {:error, "unknown hook callback: #{inspect(callback_id)}"}}
        answer(state, key, reply, :callback)
    end
  end

  defp dispatch(state, key, %{subtype: "mcp_message", request: request} = entry) do
    case Map.fetch(state.control.sdk_servers, request["server_name"]) do
      {:ok, server} ->
        dispatch_mcp(state, key, entry, server, request["message"])

      :error ->
        error =
          SdkMcp.error_response(
            Control.jsonrpc_id(request),
            -32_601,
            "Server #{inspect(request["server_name"])} not found"
          )

        answer(state, key, Control.mcp_reply(error), :callback)
    end
  end

  defp dispatch(state, key, entry) do
    case state.control.on_control_request do
      nil -> answer(state, key, unsupported(entry), :callback)
      callback -> start_callback(state, key, entry, callback)
    end
  end

  # Only a tool call runs user code, and only one the gate lets through; the
  # rest of MCP is answered inline.
  defp dispatch_mcp(state, key, entry, server, %{"method" => "tools/call"} = message) do
    case Control.gate(state.control, entry, entry.request["server_name"], message) do
      {:ok, control, entry} ->
        control = %{control | pending: Map.put(control.pending, key, entry)}

        state
        |> Control.put(control)
        |> start_task(key, fn -> SdkMcp.handle(server, message) end)

      {:refused, tool_name} ->
        Logger.warning(
          "Session refused an unapproved SDK tool call #{elem(key, 0)}: #{inspect(tool_name)}"
        )

        error =
          SdkMcp.error_response(
            Control.jsonrpc_id(entry.request),
            -32_001,
            "tool call not approved"
          )

        answer(state, key, Control.mcp_reply(error), :gate)
    end
  end

  defp dispatch_mcp(state, key, _entry, server, message),
    do: answer(state, key, Control.mcp_reply(SdkMcp.handle(server, message)), :callback)

  # The CLI's own wording for a subtype nobody handles, so it never waits.
  defp unsupported(entry),
    do: {:response, {:error, "Unsupported control request subtype: #{entry.subtype}"}}

  defp start_callback(state, {id, _offset} = key, entry, callback) do
    # Bound outside the closure, so the task copies the request and not the
    # whole session state.
    request = entry.request

    context = %{
      session: self(),
      store_key: state.store_key,
      request_id: id,
      subtype: entry.subtype
    }

    start_task(state, key, fn -> Control.call(callback, request, context) end)
  end

  # Under CallbackSupervisor rather than in the session: a callback may block on
  # a human, and the session has to keep reading stdout meanwhile. Monitored,
  # not linked, so a crash becomes an answer instead of taking the session down.
  defp start_task(state, key, fun) do
    session = self()

    case Task.Supervisor.start_child(CrowdControl.CallbackSupervisor, fn ->
           run_callback(session, key, fun)
         end) do
      {:ok, pid} ->
        control = state.control
        ref = Process.monitor(pid)

        Control.put(state, %{
          control
          | tasks: Map.put(control.tasks, key, {pid, ref}),
            pending: Map.update!(control.pending, key, &%{&1 | status: :dispatched})
        })

      {:error, reason} ->
        Logger.error("Session could not start a control callback: #{inspect(reason)}")

        answer(
          state,
          key,
          Control.failure(state.control.pending[key], "callback crashed"),
          :callback
        )
    end
  end

  # The task runs the user's code in a linked inner process and watches the
  # session, so the callback dies with its session however the session dies.
  # A session killed outright never reaches terminate/2 (it does not trap
  # exits), and a reattached one runs its unanswered requests again: without
  # this a blocked callback would live on beside its replacement. The task
  # traps exits so a cancel (terminate_child) reaches the inner process too.
  #
  # The inner process is a bare spawn_link, so it inherits no `$callers`; it is
  # given the task's own chain instead, which Task.Supervisor started as
  # `[session]`, so the callback sees `[task, session]`. Mox and Ecto sandbox
  # allowances granted to the session reach the user's callback. Those granted
  # to whoever started the session don't: a GenServer has no `$callers` of its
  # own, so the chain stops at the session.
  defp run_callback(session, key, fun) do
    Process.flag(:trap_exit, true)
    session_ref = Process.monitor(session)
    task = self()
    callers = [task | Process.get(:"$callers", [])]

    inner =
      spawn_link(fn ->
        Process.put(:"$callers", callers)
        send(task, {:callback_done, self(), capture(fun)})
      end)

    receive do
      {:callback_done, ^inner, {:ok, result}} -> send(session, {:control_result, key, result})
      # Re-raised as the task's own exit, so the session sees the crash.
      {:callback_done, ^inner, {:crashed, reason}} -> exit(reason)
      {:EXIT, ^inner, reason} -> exit(reason)
      {:DOWN, ^session_ref, :process, _pid, _reason} -> stop_inner(inner, :shutdown)
      {:EXIT, _supervisor, reason} -> stop_inner(inner, reason)
    end
  end

  defp capture(fun) do
    {:ok, fun.()}
  catch
    :error, reason ->
      {:crashed, {Exception.normalize(:error, reason, __STACKTRACE__), __STACKTRACE__}}

    :exit, reason ->
      {:crashed, reason}

    :throw, value ->
      {:crashed, {{:nocatch, value}, __STACKTRACE__}}
  end

  @spec stop_inner(pid(), term()) :: no_return()
  defp stop_inner(inner, reason) do
    Process.exit(inner, :kill)
    exit(reason)
  end

  defp arm_permission_timer(state, key) do
    control = state.control

    case {control.permission_timeout, Map.fetch(control.pending, key)} do
      {ms, {:ok, _entry}} when is_integer(ms) ->
        timer = :erlang.start_timer(ms, self(), {:permission_timeout, key})

        Control.put(state, %{
          control
          | permission_timers: Map.put(control.permission_timers, key, timer)
        })

      _infinite_or_answered ->
        state
    end
  end

  def take_task(state, key) do
    case Map.pop(state.control.tasks, key) do
      {nil, _tasks} ->
        state

      {{_pid, ref}, tasks} ->
        Process.demonitor(ref, [:flush])
        Control.put(state, %{state.control | tasks: tasks})
    end
  end

  def result(state, key, result) do
    case Map.fetch(state.control.pending, key) do
      # Answered or withdrawn while the callback ran.
      :error ->
        state

      {:ok, %{subtype: "mcp_message"}} ->
        answer(state, key, Control.mcp_reply(result), :callback)

      {:ok, entry} ->
        case Control.reply(entry, result) do
          :defer ->
            defer(state, key, entry)

          :invalid ->
            failure = Control.failure(entry, "invalid callback decision")

            # The decision itself may carry tool input or secrets: not logged.
            Logger.error(
              "Control callback for #{elem(key, 0)} (#{entry.subtype}) returned an " <>
                "invalid decision; answering #{Control.behavior(failure)}"
            )

            answer(state, key, failure, :callback)

          reply ->
            answer(state, key, reply, :callback)
        end
    end
  end

  def down(state, key, reason) do
    case Map.fetch(state.control.pending, key) do
      :error ->
        state

      {:ok, entry} ->
        Logger.error("Control callback for #{elem(key, 0)} crashed: #{inspect(reason)}")

        message =
          if entry.subtype == "mcp_message", do: "tool call crashed", else: "callback crashed"

        answer(state, key, Control.failure(entry, message), :callback)
    end
  end

  defp defer(state, {id, _offset} = key, entry) do
    control = state.control
    History.broadcast(state, {:control_request, id, entry.subtype, entry.request})

    Control.put(state, %{
      control
      | pending: Map.put(control.pending, key, %{entry | status: :deferred})
    })
  end

  # Writes the answer and forgets the request. A second answer for an id the
  # CLI already settled is harmless ("a requester ignores responses for
  # request_ids it is not waiting on"), so recovery may answer twice.
  def answer(state, {id, _offset} = key, reply, source) do
    entry = Map.fetch!(state.control.pending, key)
    {reply, frame} = encode_answer(state, id, entry, reply)
    deliver(state, key, entry, reply, frame, source)
  end

  def deliver(state, {id, _offset} = key, entry, reply, frame, source) do
    write_reply(state, id, entry, frame)
    Instrumentation.decision_event(state, id, entry, reply, source)
    state = drop_entry(state, key)
    Control.put(state, Control.answered(state.control, entry, reply))
  end

  # A decision the CLI cannot receive (a tuple or pid inside it, a malformed
  # permission update, a tool result holding either) must not crash the
  # session -- terminate/2 would destroy the sandbox -- so it becomes the
  # failure answer for its request.
  defp encode_answer(state, id, entry, reply) do
    case encode_reply(state, id, reply) do
      {:ok, frame} ->
        {reply, frame}

      :error ->
        message =
          if entry.subtype == "mcp_message",
            do: "tool returned an unencodable result",
            else: "unencodable decision"

        failure = Control.failure(entry, message)

        Logger.error(
          "Control answer for #{id} (#{entry.subtype}) cannot be encoded as JSON; " <>
            "answering #{Control.behavior(failure)}"
        )

        # Built from the request's own decoded JSON, so it always encodes.
        {:ok, frame} = encode_reply(state, id, failure)
        {failure, frame}
    end
  end

  defp write_reply(state, id, entry, frame) do
    case Lifecycle.write_frame(state, frame) do
      :ok ->
        :ok

      # A transport with a frame limit (Docker exec argv): the CLI still gets an
      # answer, an MCP error instead of a tool result it cannot receive.
      {:error, :frame_too_large} when entry.subtype == "mcp_message" ->
        Logger.warning("MCP response for #{id} exceeds the backend's frame limit")

        error =
          SdkMcp.error_response(
            Control.jsonrpc_id(entry.request),
            -32_603,
            "tool result too large for the session's transport"
          )

        {:ok, fallback} = encode_reply(state, id, Control.mcp_reply(error))

        state
        |> Lifecycle.write_frame(fallback)
        |> write_failed(state)

      error ->
        write_failed(error, state)
    end
  end

  defp write_failed(:ok, _state), do: :ok

  defp write_failed({:error, reason}, state) do
    Logger.error("Session could not write a control answer: #{inspect(reason)}")
    History.broadcast(state, {:error, {:write_failed, reason}})
  end

  def encode_reply(state, id, {:permission, decision}),
    do: Control.encode_frame(state, {:permission, id, decision})

  def encode_reply(state, id, {:response, result}),
    do: Control.encode_frame(state, {:response, id, result})

  defp drop_entry(state, key) do
    control = state.control
    {task, tasks} = Map.pop(control.tasks, key)
    stop_callback_task(task)
    {timer, timers} = Map.pop(control.permission_timers, key)
    Deadlines.cancel_timer(timer)

    Control.put(state, %{
      control
      | pending: Map.delete(control.pending, key),
        tasks: tasks,
        permission_timers: timers
    })
  end

  def stop_callback_task(nil), do: :ok

  def stop_callback_task({pid, ref}) do
    Process.demonitor(ref, [:flush])
    _ = Task.Supervisor.terminate_child(CrowdControl.CallbackSupervisor, pid)
    :ok
  end

  # The CLI no longer needs an answer (interrupt, or answered elsewhere).
  def cancel_request(state, id) do
    case Control.find(state.control, id) do
      nil ->
        state

      {key, entry} ->
        Instrumentation.decision_event(state, id, entry, :cancel, :cancel)
        state = drop_entry(state, key)
        History.broadcast(state, {:control_cancelled, id})
        state
    end
  end
end
