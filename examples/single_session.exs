# Single session: start, send a prompt, print streaming messages,
# then stop when the result arrives.
#
#   mix run examples/single_session.exs

alias CrowdControl.Session

session =
  case CrowdControl.start_session(
         model: "sonnet",
         timeout: 60_000,
         api_key: System.fetch_env!("ANTHROPIC_API_KEY")
       ) do
    {:ok, session} -> session
    {:error, reason} -> Mix.raise("Could not start the session: #{inspect(reason)}")
  end

defmodule Loop do
  def run(session) do
    receive do
      {:crowd_control, ^session, {:assistant, %{"message" => %{"content" => content}}}} ->
        Enum.each(content, fn
          %{"type" => "text", "text" => text} -> IO.puts(text)
          _ -> :ok
        end)

        run(session)

      {:crowd_control, ^session, {:result, _subtype, %{"result" => result}}} ->
        IO.puts("\n--- DONE ---\n#{result}")

      {:crowd_control, ^session, _other} ->
        run(session)
    after
      60_000 -> IO.puts("Timed out waiting for result")
    end
  end
end

try do
  Session.subscribe(session)

  case Session.send_prompt(session, "Write a haiku about Elixir.") do
    :ok -> Loop.run(session)
    {:error, reason} -> Mix.raise("Could not send the prompt: #{inspect(reason)}")
  end
after
  CrowdControl.stop_all([session])
end
