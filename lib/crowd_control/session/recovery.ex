defmodule CrowdControl.Session.Recovery do
  @moduledoc false
  # Checkpoint the cursor and session state together, then reconcile pending
  # requests with the live CLI on reattachment.

  alias CrowdControl.{Agent, Backend, SdkMcp, Store}
  alias CrowdControl.Session.{Callbacks, Control, Turns}

  # Persistence is skipped entirely for backends that cannot reattach -- a store
  # write per stdout chunk is real overhead, and Backend.Local has nothing to
  # reattach to. A torn-down session must not write either, or a late callback
  # result would resurrect the record destroy_backend/1 just deleted.
  def persist(%{persist?: false}), do: :ok
  def persist(%{backend_state: nil}), do: :ok

  def persist(state) do
    Store.put(
      state.store_key,
      Store.build(
        key: state.store_key,
        session_id: state.session_id,
        backend: state.backend,
        # Both the handle and the opts are scrubbed of credentials before they
        # touch the store -- a record can outlive the VM on disk, and nothing
        # about reattaching needs an API key. `state.opts` was scrubbed once,
        # by Options.persisted/2 (or came scrubbed from a record).
        handle: Backend.scrub(state.backend, state.backend_state),
        byte_offset: state.byte_offset,
        buffer: state.buffer,
        opts: state.opts,
        owner: state.owner,
        control:
          state.control
          |> Control.to_store()
          |> Map.merge(%{turns: Turns.to_store(state), cost: state.cost})
      )
    )
  end

  # A tool call whose first run may or may not have completed is not re-run
  # unless the tool says that is safe; the model gets an error it can act on.
  def answer_unrecoverable(state) do
    unrecoverable =
      for {key, %{subtype: "mcp_message", status: :received} = entry} <-
            Control.ordered(state.control),
          not mcp_idempotent?(state, entry),
          do: {key, entry}

    Enum.reduce(unrecoverable, state, fn {key, entry}, acc ->
      error =
        SdkMcp.error_response(
          Control.jsonrpc_id(entry.request),
          -32_603,
          "host restarted; call state unknown"
        )

      Callbacks.answer(acc, key, Control.mcp_reply(error), :callback)
    end)
  end

  defp mcp_idempotent?(state, %{request: request}) do
    case Map.fetch(state.control.sdk_servers, request["server_name"]) do
      {:ok, server} -> SdkMcp.idempotent?(server, request["message"])
      # Answered with "not found" by dispatch, which is safe to repeat.
      :error -> true
    end
  end

  # An authoritative list replaces the checkpoint. A missing list or failed
  # handshake leaves the persisted requests intact.
  def reconcile(state, {:ok, _response}, envelope) do
    case Agent.pending_permissions(state.agent, envelope) do
      nil -> finish_reconcile(state)
      live -> reconcile_permissions(state, live)
    end
  end

  def reconcile(state, _result, _envelope), do: finish_reconcile(state)

  defp reconcile_permissions(state, live) do
    live_ids = MapSet.new(live, &elem(&1, 0))

    settled =
      for {{id, _offset}, %{subtype: "can_use_tool"}} <- state.control.pending,
          not MapSet.member?(live_ids, id),
          do: id

    state = Enum.reduce(settled, state, &Callbacks.cancel_request(&2, &1))

    state =
      Enum.reduce(live, state, fn {id, request}, acc ->
        if Control.find(acc.control, id),
          do: acc,
          else: Callbacks.add_request(acc, {id, nil}, "can_use_tool", request)
      end)

    finish_reconcile(state)
  end

  def finish_reconcile(state), do: Control.put(state, %{state.control | reconciling: false})
end
