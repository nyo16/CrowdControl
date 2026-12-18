defmodule CrowdControl.FleetOptionsTest do
  # `:retry` on run/2 and run_many/3, `:budget_usd` on collect/3 and
  # run_many/3, against Backend.Mock: the test plays the CLI, answering each
  # prompt the session writes with a scripted result.
  use ExUnit.Case, async: true

  alias CrowdControl.Backend.Mock
  alias CrowdControl.{Session, Store, TestHelpers}

  def retry_execution_errors(result) do
    match?(
      {:error, %CrowdControl.Error{kind: :execution_error}},
      CrowdControl.Result.classify(result)
    )
  end

  def explode(_result), do: raise("policy bug")

  defp line(map), do: JSON.encode!(map) <> "\n"

  defp ok(fields \\ %{}) do
    Map.merge(
      %{"type" => "result", "subtype" => "success", "is_error" => false, "num_turns" => 1},
      fields
    )
  end

  defp overloaded(fields \\ %{}) do
    Map.merge(
      %{
        "type" => "result",
        "subtype" => "success",
        "is_error" => true,
        "terminal_reason" => "api_error",
        "api_error_status" => 529,
        "num_turns" => 1,
        "result" => "API Error: 529 Overloaded"
      },
      fields
    )
  end

  defp session_opts(ctl, extra \\ []),
    do: Keyword.merge([backend: {Mock, mock: ctl}, executable: "claude", timeout: 10_000], extra)

  defp prompts(ctl), do: for(%{"type" => "user", "uuid" => uuid} <- writes(ctl), do: uuid)
  defp writes(ctl), do: Enum.map(Mock.writes(ctl), &JSON.decode!/1)

  # Waits for prompt number `n` and answers it with `result` (plus `frames`
  # before it), echoing its uuid as the CLI does.
  defp answer(ctl, n, result, frames \\ []) do
    TestHelpers.wait_until(fn -> length(prompts(ctl)) >= n end)
    uuid = Enum.at(prompts(ctl), n - 1)
    lines = Enum.map(frames, &line/1) ++ [line(Map.put(result, "user_message_uuid", uuid))]
    Mock.push_events(ctl, Enum.map(lines, &{:stdout_data, &1}))
  end

  defp provisions(ctl), do: Enum.count(Mock.calls(ctl), &(&1 == :provision))

  describe "initial prompts" do
    test "the same validation as send_prompt applies before provisioning" do
      Process.flag(:trap_exit, true)
      ctl = start_supervised!({Mock, events: []})
      opts = session_opts(ctl, max_prompt_size: 2)

      for prompt <- [nil, :not_text, "a\0", <<255>>] do
        assert {:error, :invalid_prompt} = Session.start_link([prompt: prompt] ++ opts)
      end

      assert {:error, :invalid_prompt} = CrowdControl.run(nil, opts)
      assert {:error, :prompt_too_large} = CrowdControl.run("éa", opts)

      assert {:error, [{:error, :prompt_too_large}]} =
               CrowdControl.run_many("éa", [opts])

      assert Mock.calls(ctl) == []
      {:ok, pid} = Session.start_link([prompt: "é"] ++ opts)
      assert Session.current_turn(pid) == 1
      assert {:error, :prompt_too_large} = Session.send_prompt(pid, "éa")
      TestHelpers.stop_session(pid)
    end

    test "a failed initial write fails the start and tears down its checkpoint and sandbox" do
      ctl = start_supervised!({Mock, fail: %{write: :pipe_closed}})

      assert {:error, {:write_failed, :pipe_closed}} =
               CrowdControl.run("go", session_opts(ctl, timeout: 500, retry: true))

      assert [key] = Mock.destroyed(ctl)
      assert :error = Store.get(key)
      assert Enum.count(Mock.calls(ctl), &(&1 == :write)) == 1
    end
  end

  describe "scoped collection" do
    test "a caller's subscription and queued messages survive even on the same session" do
      ctl = start_supervised!({Mock, events: []})
      {:ok, pid} = Session.start_link(session_opts(ctl, prompt: "go", max_messages: 0))
      :ok = Session.subscribe(pid)
      other = self()
      send(self(), {:crowd_control, other, {:exit, 0}})
      send(self(), {:crowd_control, pid, {:error, :unrelated}})
      answer(ctl, 1, ok(%{"result" => "real"}))
      TestHelpers.wait_until(fn -> Session.get_status(pid) == :completed end)

      assert [] = Session.get_messages(pid)
      assert [{^pid, {:result, _, %{"result" => "real"}}}] = CrowdControl.collect([pid, pid], 500)
      assert_received {:crowd_control, ^other, {:exit, 0}}
      assert_received {:crowd_control, ^pid, {:error, :unrelated}}
      assert_received {:crowd_control, ^pid, {:result, _, %{"turn" => 1}}}
      refute_received {:crowd_control, ^pid, _}

      :ok = Session.send_prompt(pid, "next")
      assert {:timeout, []} = CrowdControl.collect([pid], 20)
      answer(ctl, 2, ok())
      assert_receive {:crowd_control, ^pid, {:result, _, %{"turn" => 2}}}, 2_000
      TestHelpers.stop_session(pid)
    end

    test "late results cannot replace an evicted current turn or escape to a former collector" do
      ctl = start_supervised!({Mock, events: []})
      {:ok, pid} = Session.start_link(session_opts(ctl, prompt: "one", max_messages: 1))
      :ok = Session.send_prompt(pid, "two")
      [one, two] = prompts(ctl)

      for uuid <- [two, one] do
        GenServer.cast(pid, {:stdout_data, line(ok(%{"user_message_uuid" => uuid}))})
      end

      assert [{:result, _, %{"turn" => 1}}] = Session.get_messages(pid)
      assert [{^pid, {:result, _, %{"turn" => 2}}}] = CrowdControl.collect([pid], 500)
      :ok = Session.send_prompt(pid, "three")
      GenServer.cast(pid, {:stdout_data, line(ok())})
      assert :completed = Session.get_status(pid)
      refute_received {_, ^pid, _}
      assert {:monitored_by, owners} = Process.info(pid, :monitored_by)
      refute self() in owners
      TestHelpers.stop_session(pid)
    end

    test "a deadline can expire before registration without leaving a late subscription" do
      ctl = start_supervised!({Mock, events: []})
      {:ok, pid} = Session.start_link(session_opts(ctl, prompt: "go"))
      :ok = :sys.suspend(pid)

      try do
        assert {:timeout, []} = CrowdControl.collect([pid], 20)
      after
        :sys.resume(pid)
      end

      GenServer.cast(pid, {:stdout_data, line(ok())})
      assert :completed = Session.get_status(pid)
      assert {:monitors, monitors} = Process.info(pid, :monitors)
      refute {:process, self()} in monitors
      refute_received {_, ^pid, _}
      TestHelpers.stop_session(pid)
    end

    test "a killed collector is detached without disturbing another wait" do
      ctl = start_supervised!({Mock, events: []})
      {:ok, pid} = Session.start_link(session_opts(ctl, prompt: "go"))

      [first, second] =
        for _ <- 1..2, do: Task.async(fn -> CrowdControl.collect([pid], 5_000) end)

      TestHelpers.wait_until(fn ->
        {:monitors, monitors} = Process.info(pid, :monitors)
        {:process, first.pid} in monitors and {:process, second.pid} in monitors
      end)

      Task.shutdown(first, :brutal_kill)
      answer(ctl, 1, ok())
      assert [{^pid, {:result, _, %{"turn" => 1}}}] = Task.await(second)

      TestHelpers.wait_until(fn ->
        {:monitors, monitors} = Process.info(pid, :monitors)
        {:process, first.pid} not in monitors and {:process, second.pid} not in monitors
      end)

      TestHelpers.stop_session(pid)
    end

    test "independent collectors drop sessions dead before and during a wait" do
      ctl = start_supervised!({Mock, events: []})
      {:ok, pid} = Session.start_link(session_opts(ctl, prompt: "go"))
      runs = for _ <- 1..2, do: Task.async(fn -> CrowdControl.collect([pid], 10_000) end)

      TestHelpers.wait_until(fn ->
        {:monitored_by, owners} = Process.info(pid, :monitored_by)
        Enum.all?(runs, &(&1.pid in owners))
      end)

      ref = Process.monitor(pid)
      Session.stop(pid)
      for run <- runs, do: assert([] == Task.await(run, 2_000))
      assert [] == CrowdControl.collect([pid], 500)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "run and run_many keep fast results without history and leave other events alone" do
      events = [{:stdout_data, line(ok())}, :eof]
      other = self()

      for mode <- [:one, :many] do
        ctl = start_supervised!({Mock, events: events})
        opts = session_opts(ctl, max_messages: 0)
        send(self(), {:crowd_control, other, {:result, "success", %{}}})

        case mode do
          :one ->
            assert {:result, _, %{"turn" => 1}} = CrowdControl.run("go", opts)

          :many ->
            assert [{_, {:result, _, %{"turn" => 1}}}] = CrowdControl.run_many("go", [opts])
        end

        assert_received {:crowd_control, ^other, {:result, "success", %{}}}
        refute_received {:crowd_control, _, _}
        refute_received {_, _, {:exit, _}}
        refute_received {_, _, {:result, _, _}}
      end
    end

    @tag :capture_log
    test "an abrupt session death wakes both single and fleet runs without a terminal frame" do
      for mode <- [:one, :many] do
        ctl = start_supervised!({Mock, events: []})
        opts = session_opts(ctl, timeout: :infinity)

        run =
          Task.async(fn ->
            case mode do
              :one -> CrowdControl.run("go", opts)
              :many -> CrowdControl.run_many("go", [opts])
            end
          end)

        TestHelpers.wait_until(fn -> prompts(ctl) != [] end)
        %{key: key} = Enum.find(Store.all(), &match?(%{handle: %Mock{ctl: ^ctl}}, &1))
        on_exit(fn -> Store.delete(key) end)
        [{pid, _}] = Registry.lookup(CrowdControl.SessionRegistry, key)

        TestHelpers.wait_until(fn ->
          {:monitored_by, owners} = Process.info(pid, :monitored_by)
          run.pid in owners
        end)

        Process.exit(pid, :kill)
        expected = if mode == :one, do: {:error, :session_exited}, else: []
        assert Task.await(run, 2_000) == expected
      end
    end
  end

  describe "run/2 :retry" do
    test "an overloaded result is re-sent into the same session, then succeeds" do
      ctl = start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run("hi", session_opts(ctl, retry: [base_delay_ms: 10]))
        end)

      answer(ctl, 1, overloaded())
      answer(ctl, 2, ok(%{"result" => "second time lucky"}))

      assert {:result, "success", %{"result" => "second time lucky", "turn" => 2}} =
               Task.await(run)

      assert length(prompts(ctl)) == 2
      assert provisions(ctl) == 1
    end

    test "a late first answer cannot satisfy a retry with history disabled" do
      ctl = start_supervised!({Mock, events: []})
      opts = session_opts(ctl, max_messages: 0, retry: [base_delay_ms: 0])
      run = Task.async(fn -> CrowdControl.run("hi", opts) end)

      answer(ctl, 1, overloaded())
      late = ok(%{"user_message_uuid" => hd(prompts(ctl)), "result" => "stale"})
      answer(ctl, 2, ok(%{"result" => "fresh"}), [late])

      assert {:result, _, %{"result" => "fresh", "turn" => 2}} = Task.await(run)
    end

    test "a turn that ran tools is not re-sent" do
      ctl = start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run("hi", session_opts(ctl, retry: [base_delay_ms: 10]))
        end)

      answer(ctl, 1, overloaded(%{"num_turns" => 3}))

      assert {:result, _, %{"num_turns" => 3}} = Task.await(run)
      assert length(prompts(ctl)) == 1
    end

    test "a rejected rate limit resetting beyond max_delay_ms is not waited for" do
      ctl = start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run(
            "hi",
            session_opts(ctl, retry: [base_delay_ms: 10, max_delay_ms: 5_000])
          )
        end)

      rate_limit = %{
        "type" => "rate_limit_event",
        "rate_limit_info" => %{
          "status" => "rejected",
          "resetsAt" => System.os_time(:second) + 3_600
        }
      }

      answer(ctl, 1, overloaded(%{"api_error_status" => 429}), [rate_limit])

      assert {:result, _, %{"api_error_status" => 429}} = Task.await(run)
      assert length(prompts(ctl)) == 1
    end

    test "retry_on opts in to results the default rule leaves alone" do
      ctl = start_supervised!({Mock, events: []})
      retry = [base_delay_ms: 10, retry_on: {__MODULE__, :retry_execution_errors, []}]
      run = Task.async(fn -> CrowdControl.run("hi", session_opts(ctl, retry: retry)) end)

      answer(ctl, 1, %{
        "type" => "result",
        "subtype" => "error_during_execution",
        "errors" => ["boom"]
      })

      answer(ctl, 2, ok())

      assert {:result, "success", _} = Task.await(run)
    end

    test "max_retries bounds the re-sends and the last result is returned" do
      ctl = start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run("hi", session_opts(ctl, retry: [base_delay_ms: 10, max_retries: 2]))
        end)

      for n <- 1..3, do: answer(ctl, n, overloaded(%{"result" => "API Error: 529 try #{n}"}))

      assert {:result, _, %{"result" => "API Error: 529 try 3", "turn" => 3}} = Task.await(run)
      assert length(prompts(ctl)) == 3
    end

    test "without :retry nothing is re-sent" do
      ctl = start_supervised!({Mock, events: []})
      run = Task.async(fn -> CrowdControl.run("hi", session_opts(ctl)) end)

      answer(ctl, 1, overloaded())
      assert {:result, _, %{"api_error_status" => 529}} = Task.await(run)
      assert length(prompts(ctl)) == 1
    end

    test "a bad :retry, or a retry_on that does not exist, raises before any session starts" do
      ctl = start_supervised!({Mock, events: []})

      for retry <- [:often, [retry_on: {__MODULE__, :no_such_function, []}]] do
        assert_raise ArgumentError, ~r/:retry/, fn ->
          CrowdControl.run("hi", session_opts(ctl, retry: retry))
        end
      end

      assert Mock.calls(ctl) == []
    end

    test "a retry_on that raises still stops the session" do
      ctl = start_supervised!({Mock, events: []})
      retry = [base_delay_ms: 10, retry_on: {__MODULE__, :explode, []}]

      run =
        Task.async(fn -> catch_error(CrowdControl.run("hi", session_opts(ctl, retry: retry))) end)

      answer(ctl, 1, ok())
      assert %RuntimeError{message: "policy bug"} = Task.await(run)
      assert Mock.destroy_count(ctl) == 1
    end
  end

  describe "run_many/3 :retry" do
    test "re-sends only the failing session and keeps the input order" do
      [a, b] = for _ <- 1..2, do: start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run_many("hi", [session_opts(a), session_opts(b)],
            round_timeout: :infinity,
            retry: [base_delay_ms: 10]
          )
        end)

      answer(b, 1, ok(%{"result" => "b"}))
      answer(a, 1, overloaded())
      answer(a, 2, ok(%{"result" => "a"}))

      assert [{_, {:result, _, %{"result" => "a"}}}, {_, {:result, _, %{"result" => "b"}}}] =
               Task.await(run)

      assert length(prompts(a)) == 2
      assert length(prompts(b)) == 1
    end

    test "collection deadlines are independent from session options" do
      ctl = start_supervised!({Mock, []})
      assert {:timeout, []} = CrowdControl.run_many("hi", [session_opts(ctl)], round_timeout: 1)
      assert Mock.destroy_count(ctl) == 1

      assert_raise ArgumentError, ~r/:round_timeout/, fn ->
        CrowdControl.run_many("hi", [], round_timeout: -1)
      end

      assert_raise ArgumentError, fn -> CrowdControl.run_many("hi", [], timeout: 5) end

      assert_raise ArgumentError, ~r/:budget_usd/, fn ->
        CrowdControl.run_many("hi", [], budget_usd: 0)
      end
    end
  end

  describe ":budget_usd" do
    defp started(n) do
      for _ <- 1..n do
        ctl = start_supervised!({Mock, events: []})
        {:ok, pid} = Session.start_link(session_opts(ctl, prompt: "go"))
        {ctl, pid}
      end
    end

    test "collect/3 returns what it has once the sessions together cross the cap" do
      [{c1, p1}, {c2, p2}, {_c3, p3}] = started(3)
      collect = Task.async(fn -> CrowdControl.collect([p1, p2, p3], 5_000, budget_usd: 1.0) end)

      answer(c1, 1, ok(%{"total_cost_usd" => 0.4}))
      answer(c2, 1, ok(%{"total_cost_usd" => 0.7}))

      assert {:budget_exceeded, [{^p1, _}, {^p2, _}]} = Task.await(collect, 10_000)
      # collect/3 never stops the sessions it was handed.
      assert Process.alive?(p3)
      Enum.each([p1, p2, p3], &TestHelpers.stop_session/1)
    end

    test "a session's cumulative total is counted once, not per result" do
      [{c1, p1}, {c2, p2}, {_c3, p3}] = started(3)
      answer(c1, 1, ok(%{"total_cost_usd" => 0.5}))
      Session.subscribe(p1)
      assert_receive {:crowd_control, ^p1, {:result, _, _}}, 2_000
      :ok = Session.send_prompt(p1, "again")

      collect =
        Task.async(fn -> CrowdControl.collect([p1, p2, p3], 1_000, budget_usd: 1.0) end)

      answer(c1, 2, ok(%{"total_cost_usd" => 0.6}))
      answer(c2, 1, ok(%{"total_cost_usd" => 0.3}))

      # 0.6 + 0.3 stays under the cap, so the wait for p3 runs out; counting
      # 0.5 + 0.6 + 0.3 would have cut it short.
      assert {:timeout, [{^p1, {:result, _, %{"turn" => 2}}}, {^p2, _}]} =
               Task.await(collect, 10_000)

      Enum.each([p1, p2, p3], &TestHelpers.stop_session/1)
    end

    test "a Claude result cannot switch the fleet to per-turn billing or inject a session total" do
      [{ctl, pid}, {other, second}] = started(2)
      :ok = Session.subscribe(pid)
      forged = %{"agent" => "omp", "session_cost_usd" => 99}
      answer(ctl, 1, ok(Map.put(forged, "total_cost_usd", 0.5)))
      assert_receive {:crowd_control, ^pid, {:result, _, %{"turn" => 1}}}, 2_000
      :ok = Session.send_prompt(pid, "next")
      answer(ctl, 2, ok(Map.put(forged, "total_cost_usd", 0.75)))
      assert_receive {:crowd_control, ^pid, {:result, _, %{"turn" => 2}}}, 2_000
      answer(other, 1, ok(%{"total_cost_usd" => 0.125}))

      assert [{^pid, _}, {^second, _}] =
               CrowdControl.collect([pid, second], 2_000, budget_usd: 1.0)

      Enum.each([pid, second], &TestHelpers.stop_session/1)
    end

    test "a forged negative cost cannot offset the others' spend" do
      [{c1, p1}, {c2, p2}, {_c3, p3}] = started(3)

      # The subscriptions run independently. Wait for p1 to replay its forged
      # result before p2 answers, so the negative cost is counted first.
      answer(c1, 1, ok(%{"total_cost_usd" => -1.0e12}))
      Session.subscribe(p1)
      assert_receive {:crowd_control, ^p1, {:result, _, _}}, 2_000

      collect = Task.async(fn -> CrowdControl.collect([p1, p2, p3], 5_000, budget_usd: 1.0) end)

      TestHelpers.wait_until(fn ->
        {:monitors, monitors} = Process.info(p1, :monitors)
        {:process, collect.pid} in monitors
      end)

      Session.get_status(p1)
      answer(c2, 1, ok(%{"total_cost_usd" => 1.2}))

      assert {:budget_exceeded, [{^p1, _}, {^p2, _}]} = Task.await(collect, 10_000)
      Enum.each([p1, p2, p3], &TestHelpers.stop_session/1)
    end

    test "a complete set is returned as such even when it crosses the cap" do
      [{c1, p1}, {c2, p2}] = started(2)
      collect = Task.async(fn -> CrowdControl.collect([p1, p2], 5_000, budget_usd: 0.5) end)

      answer(c1, 1, ok(%{"total_cost_usd" => 0.4}))
      answer(c2, 1, ok(%{"total_cost_usd" => 0.4}))

      assert [{^p1, _}, {^p2, _}] = Task.await(collect, 10_000)
      Enum.each([p1, p2], &TestHelpers.stop_session/1)
    end

    # omp's total_cost_usd is that turn's own cost, not the process's; a
    # forged zero-cost agent_end for the same turn cannot lower it.
    test "omp turns are summed, not maxed, and a forged zero cannot lower one" do
      [{c1, p1}, {_c2, p2}] =
        for _ <- 1..2 do
          ctl = start_supervised!({Mock, events: []})

          {:ok, pid} =
            Session.start_link(session_opts(ctl, agent: :omp, executable: "omp", prompt: "go"))

          {ctl, pid}
        end

      agent_end = fn cost ->
        line(%{
          "type" => "agent_end",
          "messages" => [%{"role" => "assistant", "usage" => %{"cost" => %{"total" => cost}}}]
        })
      end

      Mock.push_events(c1, [
        {:stdout_data, agent_end.(0.6)},
        {:stdout_data, line(%{"type" => "agent_end", "messages" => []})}
      ])

      Session.subscribe(p1)

      for _ <- 1..2,
          do: assert_receive({:crowd_control, ^p1, {:result, _, %{"turn" => 1}}}, 2_000)

      :ok = Session.send_prompt(p1, "again")

      collect = Task.async(fn -> CrowdControl.collect([p1, p2], 5_000, budget_usd: 1.0) end)
      Mock.push_events(c1, [{:stdout_data, agent_end.(0.5)}])

      assert {:budget_exceeded, [{^p1, {:result, _, %{"turn" => 2}}}]} =
               Task.await(collect, 10_000)

      Enum.each([p1, p2], &TestHelpers.stop_session/1)
    end

    test "an omp result carries earlier spend even when history evicted it" do
      [{_, other}] = started(1)
      ctl = start_supervised!({Mock, events: []})
      {:ok, pid} = Session.start_link(session_opts(ctl, agent: :omp, max_messages: 1))
      :ok = Session.subscribe(pid)

      for {turn, costs} <- [{1, [0.75, -99]}, {2, [0.25]}] do
        :ok = Session.send_prompt(pid, "next")

        messages =
          for usd <- costs,
              do: %{"role" => "assistant", "usage" => %{"cost" => %{"total" => usd}}}

        Mock.push_events(ctl, [
          {:stdout_data, line(%{"type" => "agent_end", "messages" => messages})}
        ])

        assert_receive {:crowd_control, ^pid, {:result, _, %{"turn" => ^turn}}}, 2_000
      end

      assert {:budget_exceeded, [{^pid, {:result, _, %{"turn" => 2, "total_cost_usd" => 0.25}}}]} =
               CrowdControl.collect([pid, other], 2_000, budget_usd: 1.0)

      Enum.each([pid, other], &TestHelpers.stop_session/1)
    end

    test "run_many/3 stops the sessions and starts no retry round over budget" do
      [a, b] = for _ <- 1..2, do: start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run_many("hi", [session_opts(a), session_opts(b)],
            budget_usd: 0.5,
            retry: [base_delay_ms: 10]
          )
        end)

      answer(a, 1, overloaded(%{"total_cost_usd" => 0.6}))

      assert {:budget_exceeded, [{_, {:result, _, %{"api_error_status" => 529}}}]} =
               Task.await(run)

      assert length(prompts(a)) == 1
      assert Mock.destroy_count(a) == 1 and Mock.destroy_count(b) == 1
    end

    test "run_many/3 starts no retry round once a retry has crossed the cap" do
      [a, b] = for _ <- 1..2, do: start_supervised!({Mock, events: []})

      run =
        Task.async(fn ->
          CrowdControl.run_many("hi", [session_opts(a), session_opts(b)],
            budget_usd: 0.5,
            retry: [base_delay_ms: 10, max_retries: 5]
          )
        end)

      answer(b, 1, ok(%{"total_cost_usd" => 0.1}))
      answer(a, 1, overloaded(%{"total_cost_usd" => 0.2}))
      answer(a, 2, overloaded(%{"total_cost_usd" => 0.45}))

      assert {:budget_exceeded, [{_, {:result, _, %{"total_cost_usd" => 0.45}}}, {_, _}]} =
               Task.await(run, 10_000)

      assert length(prompts(a)) == 2
    end

    test "a non-positive or non-numeric budget raises" do
      for bad <- [0, -1, "1"] do
        assert_raise ArgumentError, ~r/:budget_usd/, fn ->
          CrowdControl.collect([], 10, budget_usd: bad)
        end
      end

      assert_raise ArgumentError, fn -> CrowdControl.collect([], 10, timeout: 5) end
    end
  end
end
