defmodule CrowdControl.CrashRecoveryTest do
  use ExUnit.Case, async: true

  alias CrowdControl.Backend.Mock
  alias CrowdControl.{Reaper, Session, Store, TestHelpers}

  @tag :tmp_dir
  test "a burst of local crashes neither repeats a received command nor interrupts a sibling", %{
    tmp_dir: tmp_dir
  } do
    # The receipt is outside the session: a replacement CLI writing the same
    # command is visible even if no subscriber ever sees that process.
    cli = Path.expand("receipt-cli", tmp_dir)
    receipts = Path.expand("receipts", tmp_dir)

    File.write!(cli, ~S"""
    #!/bin/sh
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$RECEIPTS"
      printf '%s\n' '{"type":"result","subtype":"success","result":"recorded"}'
    done
    """)

    File.chmod!(cli, 0o700)
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    opts = [executable: cli, agent: :claude, env: %{"RECEIPTS" => receipts}]
    {:ok, sibling} = DynamicSupervisor.start_child(sup, {Session, opts})
    :ok = Session.subscribe(sibling)

    prompts = Enum.map(1..5, &"job-#{&1}")

    victims =
      for prompt <- prompts do
        {:ok, pid} = DynamicSupervisor.start_child(sup, {Session, [{:prompt, prompt} | opts]})
        :ok = Session.subscribe(pid)

        assert_receive {:crowd_control, ^pid, {:result, "success", %{"result" => "recorded"}}},
                       2_000

        {pid, Process.monitor(pid)}
      end

    for {pid, _ref} <- victims, do: Process.exit(pid, :kill)

    for {pid, ref} <- victims do
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 2_000
    end

    TestHelpers.wait_until(fn -> child_pids(sup) == [sibling] end)
    assert :ok = Session.send_prompt(sibling, "still here")

    assert_receive {:crowd_control, ^sibling, {:result, "success", %{"result" => "recorded"}}},
                   2_000

    assert for(line <- File.stream!(receipts), do: JSON.decode!(line)["message"]["content"]) ==
             prompts ++ ["still here"]

    assert :ok = Session.stop(sibling)
  end

  @tag :capture_log
  test "successive remote crashes recover the same sandbox and the latest partial line, not the command" do
    ctl = start_supervised!({Mock, []})
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    backend = {Mock, mock: ctl, owner: Store.new_key()}

    reaper =
      start_supervised!(
        {Reaper,
         name: nil, backends: [backend], supervisor: sup, sweep_on_boot: false, sweep_interval: 0}
      )

    {:ok, original} =
      DynamicSupervisor.start_child(sup, {Session, backend: backend, prompt: "bill once"})

    key = :sys.get_state(original).store_key
    on_exit(fn -> Store.delete(key) end)
    assert {:ok, %{byte_offset: 0, handle: handle} = record} = Store.get(key)
    Mock.set_live(ctl, [handle])

    assert %{reattached: 0, destroyed: 0, pruned: 0} = Reaper.sweep(reaper)
    assert {:error, {:already_started, ^original}} = Session.start_reattached(record)

    first = ~s({"type":"result",)
    Mock.push_events(ctl, [{:stdout_data, first}])
    await_buffer(key, first)

    # An ordinary GenServer failure invokes terminate/2, unlike :kill. Both
    # must leave the stored cursor and the live remote CLI available.
    :ok = GenServer.stop(original, :injected_crash)
    assert %{reattached: 1} = Reaper.sweep(reaper)
    [resumed] = child_pids(sup)
    assert Mock.reattach_cursor(ctl) == %{byte_offset: byte_size(first), buffer: first}
    assert %{reattached: 0} = Reaper.sweep(reaper)

    more = ~s("subtype":"success",)
    Mock.push_events(ctl, [{:stdout_data, more}])
    await_buffer(key, first <> more)
    ref = Process.monitor(resumed)
    Process.exit(resumed, :kill)
    assert_receive {:DOWN, ^ref, :process, ^resumed, :killed}, 2_000

    assert %{reattached: 1} = Reaper.sweep(reaper)
    [latest] = child_pids(sup)

    assert Mock.reattach_cursor(ctl) == %{
             byte_offset: byte_size(first <> more),
             buffer: first <> more
           }

    assert %{reattached: 0} = Reaper.sweep(reaper)

    :ok = Session.subscribe(latest)
    Mock.push_events(ctl, [{:stdout_data, ~s("result":"finished"}\n)}])

    assert_receive {:crowd_control, ^latest,
                    {:result, "success", %{"result" => "finished", "turn" => 1}}},
                   2_000

    assert [%{"type" => "user", "message" => %{"content" => "bill once"}}] =
             Enum.map(Mock.writes(ctl), &JSON.decode!/1)

    calls = Enum.frequencies(Mock.calls(ctl))
    assert %{provision: 1, exec: 1, start_reader: 3, reattach: 2} = calls
    assert Mock.destroyed(ctl) == []
    assert :ok = Session.stop(latest)
    assert Mock.destroyed(ctl) == [handle.id]
    assert :error = Store.get(key)
  end

  test "competing attachments cannot both acquire a key, and a stale snapshot cannot rewind it" do
    ctl = start_supervised!({Mock, []})
    key = Store.new_key()
    snapshot = Store.build(key: key, backend: Mock, handle: Mock.handle(ctl, key))
    cursor = %{byte_offset: 128, buffer: "partial"}
    Store.put(key, Map.merge(snapshot, cursor))
    on_exit(fn -> Store.delete(key) end)

    attempts =
      for id <- [:one, :two] do
        sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: id)

        Task.async(fn ->
          child =
            Supervisor.child_spec({Session, []}, start: {Session, :start_reattached, [snapshot]})

          DynamicSupervisor.start_child(sup, child)
        end)
      end

    results = Task.await_many(attempts)
    assert [{:ok, holder}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert {:error, {:already_started, holder}} in results
    assert Mock.reattach_cursor(ctl) == cursor
    assert Enum.count(Mock.calls(ctl), &(&1 == :start_reader)) == 1
    assert :ok = Session.stop(holder)
  end

  defp await_buffer(key, buffer) do
    TestHelpers.wait_until(fn -> match?({:ok, %{buffer: ^buffer}}, Store.get(key)) end)
  end

  defp child_pids(sup) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(sup), do: pid
  end
end
