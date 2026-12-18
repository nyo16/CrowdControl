defmodule CrowdControl.Fleet do
  @moduledoc false

  alias CrowdControl.Session

  # Includes cold VM boot and installing the agent, not just the CLI handshake.
  @start_timeout 900_000

  def start(opts_list) do
    launches = Enum.map(opts_list, &launch_options/1)
    ticket = :erlang.alias()

    try do
      {members, errors} = Enum.map_reduce(launches, [], &reserve(&1, &2, ticket))
      members = Enum.reject(members, &is_nil/1)

      try do
        with :ok <- await(members, ticket, :prepared, errors),
             :ok <- signal(members, ticket, :start),
             :ok <- await(members, ticket, :ready, []) do
          signal(members, ticket, :accept)
          {:ok, Enum.map(members, & &1.pid)}
        end
      after
        Enum.each(members, &Process.demonitor(&1.monitor, [:flush]))
      end
    after
      # A backend can finish after its caller's deadline. Do not leave its
      # late startup result in a long-lived client's mailbox.
      :erlang.unalias(ticket)
      flush(ticket)
    end
  end

  defp launch_options(opts) do
    case Keyword.pop(opts, :start_timeout, @start_timeout) do
      {ms, rest} when is_integer(ms) and ms > 0 and ms <= 4_294_967_295 -> {ms, rest}
      _ -> raise ArgumentError, ":start_timeout must be a positive timer interval in ms"
    end
  end

  defp reserve({ms, opts}, errors, ticket) do
    spec = {Session, {:launch, self(), ticket, opts}}

    case DynamicSupervisor.start_child(CrowdControl.SessionSupervisor, spec) do
      {:ok, pid} ->
        {%{pid: pid, monitor: Process.monitor(pid), deadline: now() + ms}, errors}

      {:error, :max_children} ->
        {nil, [{:error, :max_sessions_reached} | errors]}

      {:error, reason} ->
        {nil, [{:error, reason} | errors]}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # Prepare the entire batch before writing *any* prompts. A child never
  # processes queued stdout until its caller owns the ready session.
  defp await([], _ticket, _phase, errors), do: {:error, Enum.reverse(errors)}

  defp await(members, ticket, phase, errors) do
    pending = Map.new(members, &{&1.pid, &1.monitor})
    # Even the first member to prepare must still be within its deadline
    # when we authorize it to send a prompt.
    deadline = Enum.min_by(members, & &1.deadline).deadline
    wait_for(pending, members, ticket, phase, errors, deadline)
  end

  defp wait_for(pending, members, ticket, _phase, errors, _deadline)
       when map_size(pending) == 0 do
    case errors do
      [] -> :ok
      _ -> abort(members, ticket, errors, %{})
    end
  end

  defp wait_for(pending, members, ticket, phase, errors, deadline) do
    receive do
      {^ticket, pid, ^phase} when is_map_key(pending, pid) ->
        wait_for(Map.delete(pending, pid), members, ticket, phase, errors, deadline)

      {^ticket, pid, {:error, _} = error} when is_map_key(pending, pid) ->
        wait_for(Map.delete(pending, pid), members, ticket, phase, [error | errors], deadline)

      {:DOWN, ref, :process, pid, reason} when :erlang.map_get(pid, pending) == ref ->
        remaining = Enum.reject(members, &(&1.pid == pid))
        abort(remaining, ticket, [{:error, reason} | errors], Map.delete(pending, pid))
    after
      max(deadline - now(), 0) ->
        abort(members, ticket, [{:error, :start_timeout} | errors], pending)
    end
  end

  defp abort(members, ticket, errors, pending) do
    signal(members, ticket, :cancel)

    # Wait for rollback of known starts. A still-blocked provision owns its
    # cleanup: killing it would lose the result of an in-flight creation.
    for %{pid: pid, monitor: ref} <- members, not Map.has_key?(pending, pid) do
      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    {:error, Enum.reverse(errors)}
  end

  defp signal(members, ticket, command) do
    Enum.each(members, &send(&1.pid, {ticket, command}))
  end

  defp flush(ticket) do
    receive do
      {^ticket, _, _} -> flush(ticket)
    after
      0 -> :ok
    end
  end

  # Runs in the session, not in the supervisor. The monitor covers the whole
  # provisioning call, including a caller killed before it gets a child PID.
  def launch(owner, ticket, prepare, start) do
    ref = Process.monitor(owner)

    try do
      with {:ok, prepared} <- prepare.(),
           :ok <- barrier(ticket, ref, :prepared, :start, prepared),
           {:ok, ready} <- start.(prepared),
           :ok <- barrier(ticket, ref, :ready, :accept, ready) do
        {:noreply, ready}
      else
        {:cancel, state} -> {:stop, :normal, state}
        {:stop, reason} -> failed(ticket, reason)
      end
    after
      Process.demonitor(ref, [:flush])
    end
  end

  defp failed(ticket, reason) do
    send(ticket, {ticket, self(), {:error, reason}})
    {:stop, :normal, :starting}
  end

  defp barrier(ticket, ref, phase, command, state) do
    send(ticket, {ticket, self(), phase})

    receive do
      {^ticket, ^command} -> :ok
      {^ticket, :cancel} -> {:cancel, state}
      {:DOWN, ^ref, :process, _, _} -> {:cancel, state}
    end
  end
end
