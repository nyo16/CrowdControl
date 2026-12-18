# Render assistant deltas as they arrive using :include_partial_messages.
#
#   mix run examples/streaming.exs

alias CrowdControl.Session

session =
  case CrowdControl.start_session(
         model: "sonnet",
         include_partial_messages: true,
         timeout: 60_000,
         api_key: System.fetch_env!("ANTHROPIC_API_KEY")
       ) do
    {:ok, session} -> session
    {:error, reason} -> Mix.raise("Could not start the session: #{inspect(reason)}")
  end

defmodule CrowdControl.Examples.Streaming do
  def run(session) do
    receive do
      {:crowd_control, ^session,
       {:stream_event,
        %{"event" => %{"type" => "content_block_delta", "delta" => %{"text" => text}}}}} ->
        IO.write(text)
        run(session)

      {:crowd_control, ^session, {:result, _, _}} ->
        IO.puts("\n[done]")

      {:crowd_control, ^session, _} ->
        run(session)
    after
      60_000 -> IO.puts("\n[timeout]")
    end
  end
end

try do
  Session.subscribe(session)

  case Session.send_prompt(session, "Count from 1 to 10, one number per line.") do
    :ok -> CrowdControl.Examples.Streaming.run(session)
    {:error, reason} -> Mix.raise("Could not send the prompt: #{inspect(reason)}")
  end
after
  CrowdControl.stop_all([session])
end
