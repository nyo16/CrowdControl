# Drive the omp CLI (https://omp.sh/) over its JSON-RPC mode, then fan the same
# prompt across omp and Claude Code to show the message contract is identical.
# Demonstrates the `:agent` option and `CrowdControl.Agent.Omp`.
#
#   mix run examples/omp_agent.exs

prompt = "In one sentence: what is OTP?"

# --- One omp session, watched turn by turn ---

session =
  case CrowdControl.start_session(
         agent: :omp,
         # omp's own approval mode; permission_mode: "bypassPermissions" works too.
         approval_mode: "yolo",
         no_session_persistence: true,
         timeout: 120_000,
         prompt: prompt
       ) do
    {:ok, session} -> session
    {:error, reason} -> Mix.raise("Could not start omp: #{inspect(reason)}")
  end

loop = fn loop ->
  receive do
    {:crowd_control, ^session, {:system_init, init}} ->
      IO.puts("omp up: session=#{init["session_id"]} model=#{init["model"]}")
      loop.(loop)

    {:crowd_control, ^session, {:result, "success", result}} ->
      IO.puts("#{result["result"]}")
      IO.puts("(#{result["num_turns"]} turn(s), $#{result["total_cost_usd"]})")

    {:crowd_control, ^session, {:result, subtype, result}} ->
      Mix.raise("omp failed (#{subtype}): #{inspect(result["result"])}")

    {:crowd_control, ^session, _other} ->
      loop.(loop)
  after
    120_000 -> Mix.raise("Timed out waiting for omp")
  end
end

try do
  CrowdControl.Session.subscribe(session)
  loop.(loop)

  # omp keeps reading stdin after a turn, so the session is still usable.
  case CrowdControl.Session.send_prompt(session, "Now in five words.") do
    :ok -> loop.(loop)
    {:error, reason} -> Mix.raise("Could not send the follow-up: #{inspect(reason)}")
  end
after
  CrowdControl.stop_all([session])
end

# --- Mixed fan-out: omp and Claude Code, collected uniformly ---

results =
  CrowdControl.run_many(prompt, [
    [agent: :omp, approval_mode: "yolo", timeout: 120_000],
    [agent: :claude, permission_mode: "bypassPermissions", timeout: 120_000]
  ])

case results do
  {:error, reasons} ->
    Mix.raise("Could not start the mixed sessions: #{inspect(reasons)}")

  {:timeout, partial} ->
    IO.puts("only #{length(partial)} of 2 finished in time")

  results when is_list(results) ->
    Enum.each(results, fn {pid, {:result, subtype, result}} ->
      IO.puts("--- #{inspect(pid)} ---")
      IO.puts(result["result"] || subtype)
    end)
end
