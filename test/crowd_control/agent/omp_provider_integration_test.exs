defmodule CrowdControl.Agent.OmpProviderIntegrationTest do
  @moduledoc """
  Drives a real `omp --mode rpc` process against a fake OpenAI-compatible
  server, proving the generated `models.yml` actually routes a session at a
  custom endpoint. Everything else about custom providers is unit-tested; this
  is the one test that shows omp reads and honors the file.

  Needs the `omp` binary and a loopback socket, so it is excluded by default:

      mix test --include omp
  """

  use ExUnit.Case, async: false

  alias CrowdControl.Agent.Omp
  alias CrowdControl.{FakeOpenAIServer, Session, TestHelpers}

  @moduletag :omp
  @moduletag :tmp_dir
  @model "fake/vllm-model"

  setup do
    unless System.find_executable("omp") do
      raise "the :omp tests need the omp binary on PATH (https://omp.sh/)"
    end

    :ok
  end

  test "a keyless custom provider routes the turn at the fake endpoint", %{tmp_dir: cwd} do
    {:ok, server} = start_supervised({FakeOpenAIServer, model: @model})
    assert_routed_turn(server, "hello custom provider", cwd)
  end

  test "an api_key reaches the endpoint as a bearer token without touching models.yml or argv", %{
    tmp_dir: cwd
  } do
    key = "vllm-secret-#{System.unique_integer([:positive])}"
    {:ok, server} = start_supervised({FakeOpenAIServer, model: @model, api_key: key})
    {args, dir} = assert_routed_turn(server, "authed", cwd, api_key: key)

    assert Enum.all?(FakeOpenAIServer.requests(server), & &1.bearer_matches?)
    refute File.read!(Path.join(dir, "models.yml")) =~ key
    refute Enum.any?(args, &String.contains?(&1, key))
  end

  defp assert_routed_turn(server, prompt, cwd, spec \\ []) do
    spec = Keyword.put(spec, :base_url, FakeOpenAIServer.base_url(server))
    cwd = Path.expand(cwd)

    opts = [
      agent: :omp,
      custom_provider: spec,
      model: "vllm/#{@model}",
      cwd: cwd,
      no_tools: true,
      no_title: true,
      no_session_persistence: true,
      extra_args: ["--no-context-files", "--offline"],
      timeout: 60_000,
      prompt: prompt
    ]

    {_exe, args, %{"PI_CODING_AGENT_DIR" => dir}} = Omp.build_command(opts)
    on_exit(fn -> Omp.remove_provider_dir(dir) end)

    {:ok, pid} = Session.start_link(opts)
    on_exit(fn -> TestHelpers.stop_session(pid) end)
    Session.subscribe(pid)

    echo =
      receive do
        {:crowd_control, ^pid, {:result, "success", %{"result" => text}}} -> text
        {:crowd_control, ^pid, {:result, subtype, _}} -> flunk("omp returned #{subtype}")
        {:crowd_control, ^pid, {:exit, status}} -> flunk("omp exited: #{inspect(status)}")
        {:crowd_control, ^pid, {:error, reason}} -> flunk("omp failed: #{inspect(reason)}")
      after
        45_000 ->
          paths = Enum.map(FakeOpenAIServer.requests(server), &{&1.method, &1.path})
          flunk("No omp result; loopback requests: #{inspect(paths)}")
      end

    requests = FakeOpenAIServer.requests(server)
    assert Enum.any?(requests, &match?(%{method: "GET", path: "/v1/models"}, &1))

    # Discovery also makes capability probes. Inspect the turn's actual user
    # message without flattening it together with omp's runtime context.
    contents =
      for %{method: "POST", path: "/v1/chat/completions", model: @model, users: [content]} <-
            requests,
          do: content

    part = %{"type" => "text", "text" => prompt}
    plain_echo = "echo: " <> prompt

    assert Enum.any?(contents, fn
             ^prompt ->
               echo == plain_echo

             [^part] ->
               echo == plain_echo

             [%{"type" => "text", "text" => reminder}, ^part] ->
               runtime_reminder?(reminder, cwd) and echo == "echo: #{reminder}#{prompt}"

             _ ->
               false
           end)

    {args, dir}
  end

  defp runtime_reminder?(text, cwd) do
    text =~
      ~r|\A<system-reminder>\nToday: \d{4}-\d{2}-\d{2}; current working directory: '#{Regex.escape(cwd)}'\. Do not repeat this information in your reply\.\n</system-reminder>\z|
  end
end
