defmodule CrowdControl.TelemetryTest do
  # async: false -- :telemetry handlers are global, so a handler attached here
  # would also see events from any test running alongside. Events are still
  # matched on this test's own store_key, for the same reason.
  use ExUnit.Case, async: false

  alias CrowdControl.Backend.Mock
  alias CrowdControl.{SdkMcp, Session, TestHelpers}

  @events [
    [:crowd_control, :session, :start],
    [:crowd_control, :session, :stop],
    [:crowd_control, :session, :exception],
    [:crowd_control, :turn, :start],
    [:crowd_control, :turn, :stop],
    [:crowd_control, :backend, :provision, :start],
    [:crowd_control, :backend, :provision, :stop],
    [:crowd_control, :backend, :provision, :exception],
    [:crowd_control, :control, :decision],
    [:crowd_control, :rate_limit],
    [:crowd_control, :retry]
  ]

  setup do
    id = "telemetry-test-#{System.unique_integer([:positive])}"
    :ok = :telemetry.attach_many(id, @events, &__MODULE__.forward/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    :ok
  end

  def forward(event, measurements, metadata, test),
    do: send(test, {:event, event, measurements, metadata})

  def defer(_request, _context), do: :defer
  def allow(request, _context), do: {:allow, request["input"]}
  def echo(_args), do: {:ok, "ran"}

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp result(subtype, cost, extra \\ %{}) do
    line(
      Map.merge(
        %{
          "type" => "result",
          "subtype" => subtype,
          "is_error" => subtype != "success",
          "total_cost_usd" => cost
        },
        extra
      )
    )
  end

  defp can_use_tool(id) do
    line(%{
      "type" => "control_request",
      "request_id" => id,
      "request" => %{
        "subtype" => "can_use_tool",
        "tool_name" => "Bash",
        "input" => %{"command" => "ls"}
      }
    })
  end

  test "a session through its turns emits start/stop pairs with per-turn cost and error kind" do
    init = line(%{"type" => "system", "subtype" => "init", "session_id" => "s1"})

    ctl =
      start_supervised!(
        {Mock, events: [{:stdout_data, init}, {:stdout_data, result("success", 0.5)}]}
      )

    {:ok, pid} =
      Session.start_link(
        backend: {Mock, mock: ctl},
        executable: "claude",
        prompt: "one",
        timeout: 10_000
      )

    key = :sys.get_state(pid).store_key

    assert_receive {:event, [:crowd_control, :backend, :provision, :start], %{system_time: _},
                    %{store_key: ^key, backend: Mock}}

    assert_receive {:event, [:crowd_control, :backend, :provision, :stop], %{duration: _},
                    %{store_key: ^key, result: :ok}}

    assert_receive {:event, [:crowd_control, :session, :start], %{system_time: _},
                    %{store_key: ^key, backend: Mock, agent: CrowdControl.Agent.ClaudeCode}}

    assert_receive {:event, [:crowd_control, :turn, :start], _, %{store_key: ^key, turn: 1}}

    assert_receive {:event, [:crowd_control, :turn, :stop], %{duration: duration},
                    %{store_key: ^key, turn: 1} = stop},
                   2_000

    assert is_integer(duration) and duration >= 0
    assert %{cost_usd: 0.5, turn_cost_usd: 0.5, subtype: "success", error_kind: nil} = stop

    # total_cost_usd is cumulative, so the second turn costs the difference.
    :ok = Session.send_prompt(pid, "two")
    Mock.push_events(ctl, [{:stdout_data, result("success", 0.75)}])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 2} = stop},
                   2_000

    assert %{cost_usd: 0.75, turn_cost_usd: 0.25, error_kind: nil} = stop

    :ok = Session.send_prompt(pid, "three")

    Mock.push_events(ctl, [
      {:stdout_data,
       result("error_during_execution", 0.75, %{"terminal_reason" => "aborted_tools"})}
    ])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 3} = stop},
                   2_000

    assert %{subtype: "error_during_execution", error_kind: :aborted, turn_cost_usd: +0.0} = stop

    :ok = Session.stop(pid)

    assert_receive {:event, [:crowd_control, :session, :stop], %{duration: _},
                    %{store_key: ^key, status: :completed}}

    refute_received {:event, [:crowd_control, :session, :exception], _, %{store_key: ^key}}
  end

  test "omp reports each turn's full price and a cumulative session total across recovery" do
    Process.flag(:trap_exit, true)
    ctl = start_supervised!({Mock, events: []})
    {:ok, pid} = Session.start_link(backend: {Mock, mock: ctl}, agent: :omp, prompt: "one")
    key = :sys.get_state(pid).store_key

    for {turn, usd, total} <- [{1, 0.2, 0.2}, {2, 0.3, 0.5}] do
      if turn == 2, do: :ok = Session.send_prompt(pid, "two")
      Mock.push_events(ctl, [{:stdout_data, omp_result(usd)}])

      assert_receive {:event, [:crowd_control, :turn, :stop], _,
                      %{store_key: ^key, turn: ^turn, cost_usd: ^total, turn_cost_usd: ^usd}},
                     2_000
    end

    # The store checkpoint follows the telemetry event; synchronize via a call.
    assert Session.current_turn(pid) == 2
    Process.exit(pid, :kill)
    assert_receive {:EXIT, ^pid, :killed}
    {:ok, record} = CrowdControl.Store.get(key)
    {:ok, resumed} = Session.start_reattached(record)
    :ok = Session.send_prompt(resumed, "three")
    Mock.push_events(ctl, [{:stdout_data, omp_result(0.125)}])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 3, cost_usd: 0.625, turn_cost_usd: 0.125}},
                   2_000

    TestHelpers.stop_session(resumed)
  end

  defp omp_result(usd) do
    line(%{
      "type" => "agent_end",
      "messages" => [%{"role" => "assistant", "usage" => %{"cost" => %{"total" => usd}}}]
    })
  end

  test "an invalid or decreasing cumulative cost cannot inflate the next turn's delta" do
    ctl = start_supervised!({Mock, events: []})
    {:ok, pid} = Session.start_link(backend: {Mock, mock: ctl})
    key = :sys.get_state(pid).store_key

    for {usd, total, delta} <- [
          {0.5, 0.5, 0.5},
          {-1, 0.5, nil},
          {0.25, 0.5, 0.0},
          {0.75, 0.75, 0.25}
        ] do
      :ok = Session.send_prompt(pid, "next")
      frame = result("success", usd, %{"agent" => "omp", "session_cost_usd" => 100})
      Mock.push_events(ctl, [{:stdout_data, frame}])

      assert_receive {:event, [:crowd_control, :turn, :stop], _,
                      %{store_key: ^key, cost_usd: ^total, turn_cost_usd: ^delta}},
                     2_000
    end

    TestHelpers.stop_session(pid)
  end

  test "a queued prompt's result closes its own span, stamped with its own turn" do
    ctl = start_supervised!({Mock, events: []})

    {:ok, pid} =
      Session.start_link(
        backend: {Mock, mock: ctl},
        executable: "claude",
        prompt: "one",
        timeout: 10_000
      )

    key = :sys.get_state(pid).store_key
    :ok = Session.send_prompt(pid, "two")
    [u1, u2] = for turn <- [1, 2], do: CrowdControl.Protocol.prompt_uuid(key, turn)

    Mock.push_events(ctl, [{:stdout_data, result("success", 0.1, %{"user_message_uuid" => u1})}])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 1, turns: [1], turn_cost_usd: 0.1}},
                   2_000

    Mock.push_events(ctl, [{:stdout_data, result("success", 0.3, %{"user_message_uuid" => u2})}])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 2, turns: [2], turn_cost_usd: cost}},
                   2_000

    assert_in_delta cost, 0.2, 1.0e-9
    TestHelpers.stop_session(pid)
  end

  test "turn stop carries the result's usage, and a coalesced result closes every span" do
    ctl = start_supervised!({Mock, events: []})

    {:ok, pid} =
      Session.start_link(
        backend: {Mock, mock: ctl},
        executable: "claude",
        prompt: "one",
        timeout: 10_000
      )

    key = :sys.get_state(pid).store_key
    :ok = Session.send_prompt(pid, "two")

    usage = %{
      "input_tokens" => 7,
      "output_tokens" => 3,
      "cache_creation_input_tokens" => 1,
      "cache_read_input_tokens" => 40
    }

    uuids = for turn <- [1, 2], do: CrowdControl.Protocol.prompt_uuid(key, turn)

    Mock.push_events(ctl, [
      {:stdout_data, result("success", 0.1, %{"usage" => usage, "user_message_uuids" => uuids})}
    ])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 2, turns: [1, 2]} = stop},
                   2_000

    assert stop.usage == %{input: 7, output: 3, cache_creation: 1, cache_read: 40}

    # Both spans are closed: the next prompt's turn starts fresh and its
    # result, without usage, closes it with usage nil.
    :ok = Session.send_prompt(pid, "three")
    Mock.push_events(ctl, [{:stdout_data, result("success", 0.2)}])

    assert_receive {:event, [:crowd_control, :turn, :stop], _,
                    %{store_key: ^key, turn: 3, turns: [3], usage: nil}},
                   2_000

    assert %{turn_span: nil} = :sys.get_state(pid)
    TestHelpers.stop_session(pid)
  end

  test "a rate_limit_event emits [:crowd_control, :rate_limit] with a typed RateLimit" do
    frame = %{
      "type" => "rate_limit_event",
      "rate_limit_info" => %{"status" => "allowed_warning", "utilization" => 0.85}
    }

    ctl = start_supervised!({Mock, events: [{:stdout_data, line(frame)}]})

    {:ok, pid} =
      Session.start_link(backend: {Mock, mock: ctl}, executable: "claude", timeout: 10_000)

    key = :sys.get_state(pid).store_key

    assert_receive {:event, [:crowd_control, :rate_limit], %{system_time: _},
                    %{store_key: ^key, backend: Mock, rate_limit: rate_limit}},
                   2_000

    assert %CrowdControl.RateLimit{status: :allowed_warning, utilization: 0.85, raw: ^frame} =
             rate_limit

    TestHelpers.stop_session(pid)
  end

  test "a run/2 re-send emits [:crowd_control, :retry] with its delay and category" do
    ctl = start_supervised!({Mock, events: []})

    run =
      Task.async(fn ->
        CrowdControl.run("hi",
          backend: {Mock, mock: ctl},
          executable: "claude",
          timeout: 10_000,
          retry: [base_delay_ms: 5]
        )
      end)

    user_frames = fn -> Enum.count(Mock.writes(ctl), &(&1 =~ ~s("type":"user"))) end
    overloaded = %{"terminal_reason" => "api_error", "api_error_status" => 529, "num_turns" => 1}

    TestHelpers.wait_until(fn -> user_frames.() == 1 end)

    Mock.push_events(ctl, [
      {:stdout_data, result("success", 0, Map.put(overloaded, "is_error", true))}
    ])

    TestHelpers.wait_until(fn -> user_frames.() == 2 end)
    Mock.push_events(ctl, [{:stdout_data, result("success", 0)}])

    assert {:result, "success", _} = Task.await(run)

    assert_received {:event, [:crowd_control, :retry], %{delay_ms: delay},
                     %{session: session, attempt: 1, category: :overloaded}}

    assert is_pid(session) and delay in 0..5
  end

  @tag :capture_log
  test "a crashed session emits exception instead of stop" do
    Process.flag(:trap_exit, true)
    # A backend whose write raises: the session crashes in handle_call, and
    # terminate/2 runs.
    ctl = start_supervised!({Mock, events: [], fail: %{write: {:raise, "transport bug"}}})

    {:ok, pid} =
      Session.start_link(backend: {Mock, mock: ctl}, executable: "claude", timeout: 10_000)

    key = :sys.get_state(pid).store_key
    on_exit(fn -> CrowdControl.Store.delete(key) end)

    assert {{%RuntimeError{message: "transport bug"}, _stack}, _call} =
             catch_exit(Session.send_prompt(pid, "hi"))

    assert_receive {:EXIT, ^pid, {%RuntimeError{}, _stack}}, 2_000

    assert_receive {:event, [:crowd_control, :session, :exception], _,
                    %{store_key: ^key, kind: :exit, reason: {%RuntimeError{}, _}}}

    refute_received {:event, [:crowd_control, :session, :stop], _, %{store_key: ^key}}
  end

  test "a stray message no longer crashes the session" do
    ctl = start_supervised!({Mock, events: []})

    {:ok, pid} =
      Session.start_link(backend: {Mock, mock: ctl}, executable: "claude", timeout: 10_000)

    send(pid, :unexpected)
    assert Session.get_status(pid) == :starting
    assert Mock.destroy_count(ctl) == 0

    TestHelpers.stop_session(pid)
  end

  test "a failed provision is reported by the span" do
    Process.flag(:trap_exit, true)
    ctl = start_supervised!({Mock, events: [], fail: %{provision: :quota}})

    assert {:error, :quota} =
             Session.start_link(backend: {Mock, mock: ctl}, executable: "claude", timeout: 10_000)

    assert_receive {:event, [:crowd_control, :backend, :provision, :stop], _,
                    %{backend: Mock, result: :error}}
  end

  test "every permission decision is reported once, with its source" do
    ctl = start_supervised!({Mock, events: []})

    {:ok, pid} =
      Session.start_link(
        backend: {Mock, mock: ctl},
        executable: "claude",
        timeout: 10_000,
        permission_timeout: 200,
        can_use_tool: {__MODULE__, :defer, []}
      )

    key = :sys.get_state(pid).store_key
    Mock.push_events(ctl, [{:stdout_data, can_use_tool("d-respond")}])
    TestHelpers.wait_until(fn -> match?({:ok, [_]}, Session.pending_requests(pid)) end)
    :ok = Session.respond(pid, "d-respond", {:deny, "no"})

    assert_receive {:event, [:crowd_control, :control, :decision], _,
                    %{
                      store_key: ^key,
                      request_id: "d-respond",
                      tool_name: "Bash",
                      behavior: :deny,
                      source: :respond
                    }}

    Mock.push_events(ctl, [
      {:stdout_data, can_use_tool("d-cancel")},
      {:stdout_data, line(%{"type" => "control_cancel_request", "request_id" => "d-cancel"})}
    ])

    assert_receive {:event, [:crowd_control, :control, :decision], _,
                    %{request_id: "d-cancel", behavior: :cancelled, source: :cancel}},
                   2_000

    Mock.push_events(ctl, [{:stdout_data, can_use_tool("d-timeout")}])

    assert_receive {:event, [:crowd_control, :control, :decision], _,
                    %{request_id: "d-timeout", behavior: :deny, source: :timeout}},
                   2_000

    TestHelpers.stop_session(pid)

    # A fresh Mock: the stopped session's reader still polls the old one.
    ctl = start_supervised!({Mock, events: [{:stdout_data, can_use_tool("d-callback")}]})

    {:ok, pid} =
      Session.start_link(
        backend: {Mock, mock: ctl},
        executable: "claude",
        timeout: 10_000,
        can_use_tool: {__MODULE__, :allow, []}
      )

    assert_receive {:event, [:crowd_control, :control, :decision], _,
                    %{request_id: "d-callback", behavior: :allow, source: :callback}},
                   2_000

    for id <- ~w(d-respond d-cancel d-timeout d-callback) do
      refute_received {:event, [:crowd_control, :control, :decision], _, %{request_id: ^id}}
    end

    TestHelpers.stop_session(pid)
  end

  @tag :capture_log
  test "a gate refusal and an over-cap request are reported as decisions too" do
    server = SdkMcp.tool_server("app", [%{name: "echo", call: {__MODULE__, :echo, []}}])
    ctl = start_supervised!({Mock, events: []})

    {:ok, pid} =
      Session.start_link(
        backend: {Mock, mock: ctl},
        executable: "claude",
        timeout: 10_000,
        max_pending_control: 1,
        can_use_tool: {__MODULE__, :defer, []},
        sdk_mcp_servers: %{"app" => server}
      )

    key = :sys.get_state(pid).store_key

    tool_call = %{
      "type" => "control_request",
      "request_id" => "d-gate",
      "request" => %{
        "subtype" => "mcp_message",
        "server_name" => "app",
        "message" => %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "echo", "arguments" => %{}}
        }
      }
    }

    Mock.push_events(ctl, [{:stdout_data, line(tool_call)}])

    assert_receive {:event, [:crowd_control, :control, :decision], _,
                    %{
                      store_key: ^key,
                      request_id: "d-gate",
                      tool_name: "mcp__app__echo",
                      behavior: :deny,
                      source: :gate
                    }},
                   2_000

    Mock.push_events(ctl, [
      {:stdout_data, can_use_tool("d-held")},
      {:stdout_data, can_use_tool("d-cap")}
    ])

    assert_receive {:event, [:crowd_control, :control, :decision], _,
                    %{request_id: "d-cap", tool_name: "Bash", behavior: :deny, source: :cap}},
                   2_000

    refute_received {:event, [:crowd_control, :control, :decision], _, %{request_id: "d-held"}}

    TestHelpers.stop_session(pid)
  end
end
