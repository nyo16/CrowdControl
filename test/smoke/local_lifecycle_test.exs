defmodule CrowdControl.LocalLifecycleSmokeTest do
  # This module checks the shared supervisor's child set after batch rollback.
  use ExUnit.Case, async: false

  alias CrowdControl.{Session, TestHelpers}

  @stream Path.expand("../support/fake_stream_cli.sh", __DIR__)

  test "failed batch returns its occupied slots, leaving an unrelated session alone" do
    {:ok, existing} = start_local()
    on_exit(fn -> TestHelpers.stop_session(existing) end)
    before = children()
    opts = [executable: TestHelpers.fake_cli_path()]

    assert {:error, [_]} = CrowdControl.start_sessions([opts, opts ++ [release_env: :invalid]])
    assert children() == before
    assert Process.alive?(existing)
  end

  test "waves of concurrent sessions release OS children and readers" do
    for _wave <- 1..3 do
      opts = [executable: TestHelpers.fake_cli_path(), env: %{"SMOKE" => "yes"}]
      {:ok, sessions} = CrowdControl.start_sessions(List.duplicate(opts, 8))

      try do
        resources =
          for pid <- sessions do
            %{reader: reader, backend_state: handle} = :sys.get_state(pid)
            {reader, NetRunner.Process.os_pid(handle.proc)}
          end

        :ok = CrowdControl.broadcast(sessions, "hello")
        results = CrowdControl.collect(sessions, 5_000)

        assert Enum.map(results, fn {pid, {:result, "success", %{"result" => "done:hello"}}} ->
                 pid
               end) == sessions

        :ok = CrowdControl.stop_all(sessions)

        for {reader, os_pid} <- resources do
          refute Process.alive?(reader)
          assert {_, 1} = System.cmd("ps", ["-p", Integer.to_string(os_pid), "-o", "pid="])
        end
      after
        CrowdControl.stop_all(sessions)
      end
    end
  end

  test "short-lived and repeat subscribers do not accumulate live deliveries" do
    {:ok, pid} = start_local()
    on_exit(fn -> TestHelpers.stop_session(pid) end)

    for _ <- 1..32 do
      assert :ok = Task.async(fn -> Session.subscribe(pid) end) |> Task.await()
      assert :ok = Session.subscribe(pid)
    end

    TestHelpers.wait_until(fn -> Map.keys(:sys.get_state(pid).subscribers) == [self()] end)
    assert :ok = Session.send_prompt(pid, "once")
    assert_receive {:crowd_control, ^pid, {:result, "success", _}}, 5_000
    assert_receive {:crowd_control, ^pid, {:exit, 0}}, 5_000
    refute_received {:crowd_control, ^pid, {:result, _, _}}
  end

  test "50,000 streamed frames retain the latest 10,000 in order" do
    {:ok, pid} = stream(%{"FAKE_STREAM_COUNT" => "50000"})
    on_exit(fn -> TestHelpers.stop_session(pid) end)
    assert :ok = Session.send_prompt(pid, "go")
    TestHelpers.wait_until(fn -> Session.get_status(pid) == :completed end, 30_000)
    history = Session.get_messages(pid)
    assert length(history) == 10_000

    assert {:assistant, %{"message" => %{"content" => [%{"text" => "40001:" <> _}]}}} =
             hd(history)

    assert {:result, "success", %{"result" => "done"}} = List.last(history)
  end

  test "oversize unfinished line terminates the session and releases its slot" do
    {:ok, pid} = stream(%{"FAKE_STREAM_RAW" => "3000000"})
    on_exit(fn -> TestHelpers.stop_session(pid) end)
    ref = Process.monitor(pid)
    Session.subscribe(pid)
    :ok = Session.send_prompt(pid, "go")
    assert_receive {:crowd_control, ^pid, {:error, :line_too_large}}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
    refute MapSet.member?(children(), pid)
  end

  defp start_local, do: CrowdControl.start_session(executable: TestHelpers.fake_cli_path())
  defp stream(env), do: CrowdControl.start_session(executable: @stream, env: env)

  defp children do
    CrowdControl.SessionSupervisor
    |> DynamicSupervisor.which_children()
    |> MapSet.new(&elem(&1, 1))
  end
end
