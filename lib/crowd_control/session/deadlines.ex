defmodule CrowdControl.Session.Deadlines do
  @moduledoc false
  # Session owns the timer messages and expiry policy. These functions arm,
  # pause and cancel the timers in that same process.

  alias CrowdControl.Session.Control

  def cancel_timer(nil), do: :ok

  def cancel_timer(ref) do
    _ = Process.cancel_timer(ref)
    :ok
  end

  defp now_ms, do: System.system_time(:millisecond)

  def schedule_timeout(%{timeout: nil} = state), do: state
  def schedule_timeout(%{timeout: :infinity} = state), do: state

  def schedule_timeout(%{timeout: timeout} = state) when is_integer(timeout) do
    if state.timeout_ref, do: Process.cancel_timer(state.timeout_ref)
    state = %{state | timeout_ref: nil}

    # A new turn while a permission request is still open starts paused.
    if Control.blocked?(state.control) do
      Control.put(state, %{state.control | paused_remaining_ms: timeout, turn_deadline_at: nil})
    else
      arm_deadline(state, timeout)
    end
  end

  # `turn_deadline_at` is wall-clock, not monotonic: it is persisted, and a
  # monotonic reading means nothing in another VM.
  defp arm_deadline(state, ms) do
    ref = :erlang.start_timer(ms, self(), :session_timeout)
    Control.put(%{state | timeout_ref: ref}, %{state.control | turn_deadline_at: now_ms() + ms})
  end

  # Both turn timers follow the pending set.
  def sync_timer(state), do: state |> sync_deadline() |> sync_idle()

  # The turn timer stops while a human holds the turn, and resumes with what was
  # left once nothing blocks it. Driven only by the pending set, so it is
  # recomputed rather than counted.
  defp sync_deadline(%{control: control} = state) do
    blocked = Control.blocked?(control)

    cond do
      blocked and is_reference(state.timeout_ref) ->
        # `false` means it already fired; that message no longer matches
        # `timeout_ref`, and the deadline resumes as already due.
        remaining =
          case Process.cancel_timer(state.timeout_ref) do
            ms when is_integer(ms) -> ms
            _fired -> 0
          end

        Control.put(%{state | timeout_ref: nil}, %{
          control
          | paused_remaining_ms: remaining,
            turn_deadline_at: nil
        })

      not blocked and is_integer(control.paused_remaining_ms) ->
        state
        |> Control.put(%{control | paused_remaining_ms: nil})
        |> arm_deadline(control.paused_remaining_ms)

      true ->
        state
    end
  end

  # A reattached session keeps the deadline its turn already had: time spent
  # with the host down counts, so a crash loop cannot extend a turn forever.
  # sync_timer/1 then pauses it again if a restored request still blocks, or
  # resumes a paused remainder that nothing blocks any more.
  def restore_deadline(%{control: control} = state) do
    cond do
      not is_integer(state.timeout) ->
        state

      is_integer(control.paused_remaining_ms) ->
        sync_timer(state)

      is_integer(control.turn_deadline_at) ->
        state
        |> arm_deadline(max(control.turn_deadline_at - now_ms(), 0))
        |> sync_timer()

      true ->
        schedule_timeout(state)
    end
  end

  # The idle timer runs only while a prompt awaits its result and nothing else
  # explains the silence: no permission request is pending, and no interrupt
  # grace is already running. Recomputed, never paused: an answered permission
  # request or a reattach starts a fresh `idle_timeout`.
  def sync_idle(%{control: %{idle_timeout: nil}} = state), do: state

  def sync_idle(%{control: control} = state) do
    idle? =
      state.prompt_seq > state.attributed_seq and not is_nil(state.backend_state) and
        is_nil(control.grace_ref) and not Control.blocked?(control)

    cond do
      not idle? -> cancel_idle(state)
      is_nil(control.idle_ref) -> arm_idle(state)
      true -> state
    end
  end

  # Output arrived: an armed timer starts over. An unarmed one stays unarmed
  # until sync_idle/1 decides.
  def reset_idle(%{control: %{idle_ref: nil}} = state), do: state
  def reset_idle(state), do: state |> cancel_idle() |> arm_idle()

  defp arm_idle(%{control: control} = state) do
    ref = :erlang.start_timer(control.idle_timeout, self(), :idle_timeout)
    Control.put(state, %{control | idle_ref: ref})
  end

  def cancel_idle(%{control: %{idle_ref: nil}} = state), do: state

  def cancel_idle(%{control: control} = state) do
    cancel_timer(control.idle_ref)
    Control.put(state, %{control | idle_ref: nil})
  end

  def clear_grace(%{control: %{grace_ref: nil}} = state), do: state

  def clear_grace(%{control: control} = state) do
    cancel_timer(control.grace_ref)
    Control.put(state, %{control | grace_ref: nil})
  end
end
