defmodule CrowdControl.Backend.LocalTest do
  use ExUnit.Case, async: true

  alias CrowdControl.Backend
  alias CrowdControl.Backend.Local
  alias CrowdControl.TestHelpers

  describe "destroy/1 idempotency" do
    test "is safe to call twice and does not re-run the kill escalation" do
      handle = exec_fake_cli(env: %{"FOO" => "bar"})

      # fake_cli runs exactly one prompt cycle then exits, so driving a prompt
      # is what makes the subprocess finish on its own. That puts the first
      # destroy/1 on the already-exited path rather than the kill path.
      Local.write(handle, ~s({"type":"user","message":{"role":"user","content":"hi"}}\n))
      assert {:ok, _status} = Local.await_exit(handle, 5_000)

      assert :ok = Local.destroy(handle)
      refute Process.alive?(handle.proc)

      # A second destroy/1 must not block on the kill escalation. That path
      # costs up to @kill_wait_timeout (1s) twice; the reap probe short-circuits
      # for an exited process, so this has to come back promptly.
      {elapsed_us, :ok} = :timer.tc(fn -> Local.destroy(handle) end)

      assert elapsed_us < 500_000,
             "second destroy/1 took #{div(elapsed_us, 1000)}ms — it re-ran the kill escalation"
    end

    test "destroy/1 on a live subprocess escalates, and a repeat is still cheap" do
      handle = exec_fake_cli(env: %{"FAKE_CLI_SLEEP" => "30"})

      assert Local.alive?(handle)
      assert :ok = Local.destroy(handle)

      TestHelpers.wait_until(fn -> not Local.alive?(handle) end)

      {elapsed_us, :ok} = :timer.tc(fn -> Local.destroy(handle) end)

      assert elapsed_us < 500_000,
             "repeat destroy/1 after a kill took #{div(elapsed_us, 1000)}ms"
    end

    test "destroy/1 on a provisioned-but-never-exec'd handle is a no-op" do
      {:ok, handle} = Local.provision([])
      assert handle.proc == nil

      assert :ok = Local.destroy(handle)
      assert :ok = Local.destroy(handle)
    end
  end

  describe "credential handoff" do
    test "large quoted environment and an immediate binary prompt reach separate consumers" do
      value = String.duplicate("a'b", 10_000)
      prompt = <<"not shell input\n", 0, 255, "end\n">>
      {:ok, handle} = Local.provision([])
      args = ["-c", ~s/printf %s "$TOKEN"; exec cat/]
      {:ok, handle} = Local.exec(handle, "/bin/sh", args, %{"TOKEN" => value})

      try do
        :ok = Local.write(handle, prompt)
        :ok = NetRunner.Process.close_stdin(handle.proc)
        assert read_all(handle.proc, []) == value <> prompt
      after
        Local.destroy(handle)
      end
    end

    for phase <- ["before", "after"] do
      @phase phase
      test "SIGKILL of the BEAM #{@phase} env handoff leaves no child or credential staging" do
        # A short private TMPDIR also fits Darwin's Unix socket path limit.
        dir = Path.join("/tmp", "cc-" <> Base.encode16(:crypto.strong_rand_bytes(8)))
        File.mkdir!(dir)
        File.chmod!(dir, 0o700)
        on_exit(fn -> File.rm_rf!(dir) end)
        File.mkdir!(Path.join(dir, "cc_env_unrelated"))

        script = Path.expand("../../support/local_crash_probe.exs", __DIR__)

        argv = [
          "--erl",
          "+S 2:2",
          "-pa",
          Application.app_dir(:crowd_control, "ebin"),
          "-pa",
          Application.app_dir(:net_runner, "ebin"),
          script,
          @phase
        ]

        port =
          Port.open({:spawn_executable, System.find_executable("elixir")}, [
            :binary,
            :exit_status,
            {:line, 1_024},
            args: argv,
            env: [{~c"TMPDIR", String.to_charlist(dir)}]
          ])

        secret = Base.url_encode64(:crypto.strong_rand_bytes(32))
        true = Port.command(port, secret <> "\n")

        try do
          assert_receive {^port, {:data, {:eol, "READY " <> ids}}}, 10_000
          [vm, shepherd] = String.split(ids)
          {children, 0} = System.cmd("pgrep", ["-P", shepherd])
          [cli] = String.split(children)
          pids = Enum.join([cli, shepherd], ",")
          {argv, 0} = System.cmd("ps", ["-ww", "-p", pids, "-o", "command="])
          refute argv =~ secret
          assert File.ls!(dir) == ["cc_env_unrelated"]

          assert {_, 0} = System.cmd("kill", ["-KILL", vm])
          assert_receive {^port, {:exit_status, status}}, 5_000
          assert status != 0

          TestHelpers.wait_until(fn ->
            match?({_, 1}, System.cmd("ps", ["-p", pids, "-o", "pid="]))
          end)

          assert File.ls!(dir) == ["cc_env_unrelated"]
        after
          if Port.info(port), do: Port.close(port)
        end
      end
    end
  end

  describe "reattach contract" do
    test "reports itself as non-reattachable" do
      refute Local.reattachable?()
      refute Backend.reattachable?(Local)
    end

    test "list_live/1 is always empty — a dead local subprocess is not recoverable" do
      assert {:ok, []} = Local.list_live([])
      assert {:ok, []} = Local.list_live(owner: "anything")
    end

    test "reattach/2 is unsupported" do
      {:ok, handle} = Local.provision([])
      assert {:error, :not_supported} = Local.reattach(handle, Backend.new_cursor())
    end
  end

  describe "write/2" do
    test "writes iodata and returns NetRunner errors for closed and dead pipes" do
      {:ok, handle} = Local.provision([])
      {:ok, handle} = Local.exec(handle, "/bin/cat", [], %{})

      try do
        assert :ok = Local.write(handle, ["a", [0, "b"]])
        assert :ok = NetRunner.Process.close_stdin(handle.proc)
        assert {:error, :closed} = Local.write(handle, "lost")
        assert read_all(handle.proc, []) == <<"a", 0, "b">>
      after
        Local.destroy(handle)
      end

      assert {:error, :process_exited} = Local.write(handle, "lost")
    end
  end

  describe "reader contract" do
    test "checks byte credit between reads and resumes only at the low watermark" do
      {:ok, handle} = Local.provision(max_inflight_bytes: 8)
      {:ok, reader} = Local.start_reader(%{handle | proc: self()}, self(), Backend.new_cursor())

      assert_receive {:"$gen_call", first, {:read, :stdout, 8}}
      GenServer.reply(first, {:ok, "123"})
      assert_receive {:"$gen_cast", {:stdout_data, "123"}}
      assert_receive {:"$gen_call", second, {:read, :stdout, 5}}

      # Acks sent during a blocking read must be consumed before the next
      # call, not left indefinitely in the reader's mailbox.
      send(reader, {:cc_ack, 3})
      GenServer.reply(second, {:ok, "45"})
      assert_receive {:"$gen_cast", {:stdout_data, "45"}}
      assert_receive {:"$gen_call", third, {:read, :stdout, 6}}
      assert {:messages, []} = Process.info(reader, :messages)

      GenServer.reply(third, {:ok, "6789ab"})
      assert_receive {:"$gen_cast", {:stdout_data, "6789ab"}}
      send(reader, {:cc_ack, 3})
      refute_receive {:"$gen_call", _, {:read, :stdout, _}}, 50

      send(reader, {:cc_ack, 1})
      assert_receive {:"$gen_call", last, {:read, :stdout, 4}}
      GenServer.reply(last, :eof)
      assert_receive {:"$gen_cast", :eof}
    end

    test "a real session keeps reading through repeated pauses mid-line" do
      {:ok, session} =
        CrowdControl.Session.start_link(
          executable: TestHelpers.fake_cli_path(),
          backend: {Local, max_inflight_bytes: 16},
          prompt: "hello"
        )

      try do
        CrowdControl.Session.subscribe(session)
        assert_receive {:crowd_control, ^session, {:result, "success", _}}, 5_000
      after
        TestHelpers.stop_session(session)
      end
    end

    test "a read failure ends the stream exactly once" do
      {:ok, reader} = Local.start_reader(%Local{proc: self()}, self(), Backend.new_cursor())
      ref = Process.monitor(reader)
      assert_receive {:"$gen_call", from, {:read, :stdout, _}}
      GenServer.reply(from, {:error, :closed})
      assert_receive {:"$gen_cast", :eof}
      assert_receive {:DOWN, ^ref, :process, ^reader, :normal}
      refute_received {:"$gen_cast", _}
    end

    test "drains the last stdout bytes when exit notification wins the race with a parked read" do
      test = self()
      {:ok, _reader} = Local.start_reader(%Local{proc: test}, test, Backend.new_cursor())

      for reply <- [{:error, :process_exited}, {:ok, "final result\n"}, :eof] do
        assert_receive {:"$gen_call", from, {:read, :stdout, _}}
        GenServer.reply(from, reply)
      end

      assert_receive {:"$gen_cast", {:stdout_data, "final result\n"}}
      assert_receive {:"$gen_cast", :eof}
    end

    test "start_reader/3 links to the caller and casts stdout then :eof" do
      handle = exec_fake_cli([])

      # Stand in for the Session: start_reader/3 casts to whatever pid it is
      # given, so a plain GenServer-less receive loop cannot be used -- collect
      # via a relay process that forwards casts back to the test.
      test_pid = self()
      relay = spawn_link(fn -> relay_loop(test_pid) end)

      assert {:ok, reader} = Local.start_reader(handle, relay, Backend.new_cursor())
      assert is_pid(reader)

      Local.write(handle, ~s({"type":"user","message":{"role":"user","content":"hi"}}\n))

      assert_receive {:cast, {:stdout_data, data}}, 5_000
      assert is_binary(data)

      assert_receive {:cast, :eof}, 5_000

      Local.destroy(handle)
    end
  end

  defp read_all(proc, acc) do
    case NetRunner.Process.read(proc) do
      {:ok, chunk} -> read_all(proc, [chunk | acc])
      :eof -> acc |> Enum.reverse() |> IO.iodata_to_binary()
      {:error, :process_exited} -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp exec_fake_cli(opts) do
    {:ok, handle} = Local.provision(opts)
    env = CrowdControl.CLI.build_env(opts)
    {:ok, handle} = Local.exec(handle, TestHelpers.fake_cli_path(), [], env)
    handle
  end

  # GenServer.cast/2 to a plain pid delivers {:"$gen_cast", msg}.
  defp relay_loop(test_pid) do
    receive do
      {:"$gen_cast", msg} ->
        send(test_pid, {:cast, msg})
        relay_loop(test_pid)
    end
  end
end
