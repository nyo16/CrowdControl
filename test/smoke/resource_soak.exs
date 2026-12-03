# Run in a dedicated VM: MIX_ENV=test mix run test/smoke/resource_soak.exs
# CC_SOAK_WAVES changes the measured wave count (one extra wave warms caches).
defmodule CrowdControl.ResourceSoak do
  alias CrowdControl.{Session, Store, TestHelpers}

  def run(waves) when waves > 0 do
    # NetRunner's Unix socket path must also fit on Darwin.
    dir = Path.join("/tmp", "cc-soak-" <> Store.new_key())
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    System.put_env("TMPDIR", dir)
    baseline = {slots(), Store.all()}

    try do
      for wave <- 0..waves do
        latency = Task.async(&cycle/0) |> Task.await(20_000)
        TestHelpers.wait_until(fn -> {slots(), Store.all()} == baseline end)
        [] = File.ls!(dir)

        IO.puts(
          "wave=#{wave} ok_turn_us=#{latency} fds=#{fds()} beam_bytes=#{:erlang.memory(:total)}"
        )
      end
    after
      # Leave evidence intact on failure rather than recursively removing it.
      File.rmdir(dir)
    end
  end

  defp cycle do
    opts = [executable: TestHelpers.fake_cli_path(), env: %{"CC_SOAK" => "1"}]
    {:ok, pids} = CrowdControl.start_sessions([opts, opts, Keyword.put(opts, :timeout, 1_000)])
    [normal, killed, expired] = pids

    try do
      resources =
        for pid <- pids do
          :ok = Session.subscribe(pid)

          receive do
            {:crowd_control, ^pid, {:system_init, _}} -> :ok
          after
            5_000 -> raise "no init for #{inspect(pid)}"
          end

          %{reader: reader, backend_state: handle} = :sys.get_state(pid)
          {reader, NetRunner.Process.os_pid(handle.proc)}
        end

      {us, :ok} = :timer.tc(fn -> turn(normal) end)
      Process.exit(killed, :kill)

      receive do
        {:crowd_control, ^expired, {:timeout, :session_expired}} -> :ok
      after
        5_000 -> raise "missing session timeout"
      end

      Session.stop(normal)
      TestHelpers.wait_until(fn -> Enum.all?(pids, &(not Process.alive?(&1))) end)

      for {reader, os_pid} <- resources do
        TestHelpers.wait_until(fn -> not Process.alive?(reader) end)

        TestHelpers.wait_until(fn ->
          match?({_, 1}, System.cmd("ps", ["-p", to_string(os_pid), "-o", "pid="]))
        end)
      end

      us
    after
      CrowdControl.stop_all(pids)
    end
  end

  defp turn(pid) do
    :ok = Session.send_prompt(pid, "soak")

    receive do
      {:crowd_control, ^pid, {:result, "success", %{"result" => "done:soak"}}} -> :ok
    after
      5_000 -> raise "missing turn result"
    end
  end

  defp slots, do: DynamicSupervisor.count_children(CrowdControl.SessionSupervisor).active

  defp fds do
    if File.dir?("/proc/self/fd") do
      length(File.ls!("/proc/self/fd"))
    else
      {out, 0} = System.cmd("lsof", ["-nP", "-a", "-p", System.pid(), "-Ff"])
      length(Regex.scan(~r/^f\d+$/m, out))
    end
  end
end

CrowdControl.ResourceSoak.run(String.to_integer(System.get_env("CC_SOAK_WAVES", "8")))
