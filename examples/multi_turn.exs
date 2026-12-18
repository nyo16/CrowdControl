# Multi-turn conversation against a single session: send a prompt,
# wait for its result, then send a follow-up.
#
#   mix run examples/multi_turn.exs

alias CrowdControl.Session

session =
  case CrowdControl.start_session(
         model: "sonnet",
         timeout: 120_000,
         api_key: System.fetch_env!("ANTHROPIC_API_KEY")
       ) do
    {:ok, session} -> session
    {:error, reason} -> Mix.raise("Could not start the session: #{inspect(reason)}")
  end

defmodule Turn do
  def ask(session, prompt) do
    IO.puts("> #{prompt}")
    with :ok <- Session.send_prompt(session, prompt), do: wait_for_result(session)
  end

  defp wait_for_result(session) do
    receive do
      {:crowd_control, ^session, {:result, "success", %{"result" => result}}} ->
        IO.puts("< #{result}\n")
        :ok

      {:crowd_control, ^session, {:result, subtype, _}} ->
        {:error, subtype}

      {:crowd_control, ^session, _other} ->
        wait_for_result(session)
    after
      60_000 -> {:error, :timeout}
    end
  end
end

try do
  Session.subscribe(session)

  with :ok <- Turn.ask(session, "Name a small Elixir library."),
       :ok <- Turn.ask(session, "What does it do, in one sentence?"),
       :ok <- Turn.ask(session, "Who maintains it?") do
    :ok
  else
    {:error, reason} -> Mix.raise("Turn failed: #{inspect(reason)}")
  end
after
  CrowdControl.stop_all([session])
end
