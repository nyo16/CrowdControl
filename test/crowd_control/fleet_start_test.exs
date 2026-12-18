defmodule CrowdControl.FleetStartTest do
  use ExUnit.Case, async: false

  alias CrowdControl.Backend.Mock

  defmodule Pending do
    @behaviour CrowdControl.Backend

    @impl true
    def provision(opts) do
      send(opts[:test], {:provision, opts[:mock], self()})

      receive do
        :release -> Mock.provision(opts)
      end
    end

    @impl true
    defdelegate exec(handle, cmd, args, env), to: Mock
    @impl true
    defdelegate start_reader(handle, session, cursor), to: Mock
    @impl true
    defdelegate write(handle, data), to: Mock
    @impl true
    defdelegate await_exit(handle, timeout), to: Mock
    @impl true
    defdelegate alive?(handle), to: Mock
    @impl true
    defdelegate destroy(handle), to: Mock
    @impl true
    defdelegate list_live(opts), to: Mock
    @impl true
    defdelegate reattach(handle, cursor), to: Mock
  end

  defp options(ctl) do
    [backend: {Pending, test: self(), mock: ctl}, prompt: "once", start_timeout: 5_000]
  end

  test "two provisions overlap; readiness and result order follow the inputs" do
    [a, b] = for _ <- 1..2, do: start_supervised!({Mock, []})
    opts = [options(a), options(b)]
    start = Task.async(fn -> CrowdControl.start_sessions(opts) end)
    assert_receive {:provision, ^a, first}, 2_000
    assert_receive {:provision, ^b, second}, 2_000
    send(second, :release)
    send(first, :release)
    assert {:ok, [^first, ^second]} = Task.await(start)
    assert [_] = Mock.writes(a)
    assert [_] = Mock.writes(b)
    CrowdControl.stop_all([first, second])
  end

  test "one preparation failure rolls back siblings without sending a paid prompt" do
    good = start_supervised!({Mock, []})
    bad = start_supervised!({Mock, fail: %{provision: :refused}})
    opts = for ctl <- [good, bad], do: [backend: {Mock, mock: ctl}, prompt: "once"]
    assert {:error, [{:error, :refused}]} = CrowdControl.start_sessions(opts)
    assert Mock.writes(good) == []
    assert Mock.destroy_count(good) == 1
  end

  test "a provision completing after the deadline cleans up without delivering a prompt" do
    ctl = start_supervised!({Mock, []})
    opts = Keyword.put(options(ctl), :start_timeout, 50)
    task = Task.async(fn -> CrowdControl.start_session(opts) end)
    assert_receive {:provision, ^ctl, pid}, 2_000
    assert {:error, :start_timeout} = Task.await(task)
    assert_rollback(pid, ctl)
  end

  test "losing the startup caller rolls back an outstanding provision" do
    ctl = start_supervised!({Mock, []})
    opts = options(ctl)
    {owner, ref} = spawn_monitor(fn -> CrowdControl.start_sessions([opts]) end)
    assert_receive {:provision, ^ctl, pid}, 2_000
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    assert_rollback(pid, ctl)
  end

  defp assert_rollback(pid, ctl) do
    ref = Process.monitor(pid)
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert Mock.writes(ctl) == []
    assert Mock.destroy_count(ctl) == 1
  end
end
