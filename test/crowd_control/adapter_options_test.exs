defmodule CrowdControl.AdapterOptionsTest do
  use ExUnit.Case, async: true

  alias CrowdControl.Backend.{Docker, Mock, Sandboxd}
  alias CrowdControl.Provider.Endpoint
  alias CrowdControl.{Session, Store, TestHelpers}
  alias CrowdControl.Session.Options

  defmodule Substrate do
    @behaviour CrowdControl.Provider

    @impl true
    def acquire(opts) do
      parent = Keyword.fetch!(opts, :observer)
      send(parent, {:acquire, opts})

      adapter = fn request ->
        send(parent, {:request, request.method, request.url.path, request.body})

        body =
          case request.url.path do
            "/v1/status" ->
              %{
                "started" => false,
                "alive" => false,
                "bytes" => 0,
                "exit_status" => nil,
                "capabilities" => ["max_stream_bytes"]
              }

            _ ->
              %{"ok" => true}
          end

        {request, Req.Response.new(status: 200, body: body)}
      end

      endpoint = %Endpoint{
        base_url: "http://sandbox.test",
        token: "token",
        req_options: [adapter: adapter]
      }

      {:ok, opts[:session_key], endpoint}
    end

    @impl true
    def reconnect(_handle), do: {:error, :not_supported}
    @impl true
    def release(_handle), do: :ok
    @impl true
    def list_live(_opts), do: {:ok, []}
  end

  test "omp and the substrate each get their own provider and secrets" do
    public = [
      executable: "/opt/omp",
      timeout: 60_000,
      max_stream_bytes: 8192,
      prompt: "private",
      model: "outer",
      provider: "gateway",
      custom_provider: [base_url: "http://gateway.test/v1", api_key: "agent-secret"],
      backend:
        {Sandboxd,
         model: "inner",
         sandbox_agent_dir: "/work//agent",
         max_inflight_bytes: 512,
         owner: "team",
         timeout: 5_000,
         provider:
           {Substrate,
            observer: self(), session_key: "wrong", timeout: 400, token_provider: "infra-secret"}}
    ]

    resolved = Options.resolve(public, "session")
    assert resolved.session[:timeout] == 60_000
    assert resolved.backend_opts[:timeout] == 5_000
    {exe, args, env} = resolved.agent.build_command(resolved.agent_opts)
    assert {"--model", "inner"} in Enum.zip(args, tl(args))
    assert {"--provider", "gateway"} in Enum.zip(args, tl(args))
    assert env["OMP_CUSTOM_PROVIDER_KEY"] == "agent-secret"
    assert env["PI_CODING_AGENT_DIR"] == "/work/agent"

    assert Keyword.take(resolved.agent_opts, [
             :session_key,
             :owner,
             :prompt,
             :timeout,
             :max_inflight_bytes
           ]) == []

    assert {:ok, handle} = Sandboxd.provision(resolved.backend_opts)
    assert_receive {:acquire, config}
    assert config[:owner] == "team"
    assert config[:session_key] == "session"
    assert config[:timeout] == 400
    assert config[:session_timeout] == 60_000
    assert config[:token_provider] == "infra-secret"

    assert Keyword.take(config, [
             :prompt,
             :model,
             :agent_opts,
             :custom_provider,
             :max_stream_bytes,
             :max_inflight_bytes
           ]) == []

    assert {:ok, handle} = Sandboxd.exec(handle, exe, args, env)
    assert_receive {:request, :put, "/v1/files/work/agent/models.yml", body}
    assert body =~ "gateway.test"
    refute body =~ "agent-secret"
    assert_receive {:request, :get, "/v1/status", _}
    assert_receive {:request, :post, "/v1/exec", payload}
    assert JSON.decode!(IO.iodata_to_binary(payload))["max_stream_bytes"] == 8192
    assert handle.config[:max_inflight_bytes] == 512
    refute inspect(handle) =~ "agent-secret"
  end

  test "a turn deadline never sets an implicit HTTP timeout or bypasses endpoint policy" do
    resolved =
      Options.resolve(
        [
          backend: Docker,
          timeout: :infinity,
          api_url: "https://private.test",
          api_key: "agent-secret"
        ],
        "id"
      )

    refute Keyword.has_key?(resolved.backend_opts, :timeout)
    refute Keyword.has_key?(resolved.backend_opts, :api_key)
    assert resolved.backend_opts[:api_url] == "https://private.test"
    assert resolved.agent_opts[:api_url] == "https://private.test"
  end

  defmodule Dialect do
    @behaviour CrowdControl.Agent

    @impl true
    def option_keys, do: [:style, :hooks, :can_use_tool]
    @impl true
    def build_command(opts), do: {"other", [Keyword.fetch!(opts, :style)], %{}}
    @impl true
    def capabilities, do: [:control]
    @impl true
    def hook_callbacks(opts), do: %{"custom" => opts[:hooks]}
    @impl true
    def init_frames(opts), do: ["OPEN #{opts[:style]}\n"]
    @impl true
    def reattach_frames(_opts), do: ["RESUME\n"]
    @impl true
    def handshake_id("RESUME\n"), do: "resume"
    def handshake_id("OPEN " <> _), do: "open"
    @impl true
    def pending_permissions(%{"waiting" => id}),
      do: [{id, %{"tool_name" => "Bash", "input" => %{}}}]

    @impl true
    def encode_prompt(prompt, _seq, opts), do: "#{opts[:style]}:#{prompt}\n"
    @impl true
    def encode_control({:response, id, {:ok, %{"accepted" => true}}}, _opts), do: "ACK #{id}\n"
    @impl true
    def decode_line("ready"),
      do: {:system_init, %{"session_id" => "id", "claude_code_version" => "0.1.0"}}

    def decode_line("hook"),
      do: {:control_request, "hook-id", "hook_callback", %{"callback_id" => "custom"}}

    def decode_line("resumed"),
      do: {:control_response, "resume", {:ok, %{}}, %{"waiting" => "req"}}
  end

  def accept(_request, _ctx), do: {:ok, %{"accepted" => true}}
  def defer(_request, _ctx), do: :defer

  test "a custom control dialect owns its hook ids, handshake and reattach inventory" do
    ctl = start_supervised!({Mock, events: []})

    opts = [
      agent: Dialect,
      hooks: {__MODULE__, :accept, []},
      can_use_tool: {__MODULE__, :defer, []},
      style: "outer",
      backend: {Mock, mock: ctl, style: "inner"}
    ]

    {:ok, pid} = Session.start_link([prompt: "hi"] ++ opts)
    :ok = Session.subscribe(pid)
    assert Mock.writes(ctl) == ["OPEN inner\n", "inner:hi\n"]
    Mock.push_events(ctl, [{:stdout_data, "ready\nhook\n"}])
    assert_receive {:crowd_control, ^pid, {:system_init, %{"session_id" => "id"}}}, 2_000
    TestHelpers.wait_until(fn -> "ACK hook-id\n" in Mock.writes(ctl) end)

    # Both attachments consume the same mock queue. A normal session stop
    # returns before its linked reader has necessarily stopped polling.
    reader = :sys.get_state(pid).reader
    ref = Process.monitor(reader)
    TestHelpers.stop_session(pid)
    assert_receive {:DOWN, ^ref, :process, ^reader, :normal}, 2_000

    key = Store.new_key()
    record = Store.build(key: key, backend: Mock, handle: Mock.handle(ctl, key), opts: opts)
    {:ok, resumed} = Session.start_reattached(record)
    :ok = Session.subscribe(resumed)
    assert "RESUME\n" in Mock.writes(ctl)
    Mock.push_events(ctl, [{:stdout_data, "resumed\n"}])
    assert_receive {:crowd_control, ^resumed, {:control_request, "req", "can_use_tool", _}}, 2_000
    TestHelpers.stop_session(resumed)
  end
end
