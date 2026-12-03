# Run only by Backend.LocalTest, in a disposable BEAM with its own TMPDIR.
alias CrowdControl.Backend.Local
alias CrowdControl.TestHelpers

[phase] = System.argv()
{:ok, _} = Application.ensure_all_started(:net_runner)
secret = IO.read(:line) |> String.trim_trailing("\n")
parent = self()

if phase == "before" do
  # NetRunner registers its watcher after fork/UDS cleanup but before
  # start_link returns. Park it there: the wrapper exists and has no stdin yet.
  :ok = :sys.suspend(NetRunner.WatcherSupervisor)
end

spawn_link(fn ->
  {:ok, handle} = Local.provision([])
  args = ["-c", ~s/printf %s "$CC_PROBE"; exec sleep 30/]
  {:ok, handle} = Local.exec(handle, "/bin/sh", args, %{"CC_PROBE" => secret})
  {:ok, ^secret} = NetRunner.Process.read(handle.proc)
  send(parent, :handed_off)
  Process.sleep(:infinity)
end)

if phase == "before" do
  watcher = Process.whereis(NetRunner.WatcherSupervisor)

  TestHelpers.wait_until(fn ->
    Process.info(watcher, :message_queue_len) != {:message_queue_len, 0}
  end)
else
  receive do
    :handed_off -> :ok
  end
end

[shepherd] =
  for port <- Port.list(),
      {:name, name} <- [Port.info(port, :name)],
      Path.basename(to_string(name)) == "shepherd",
      {:os_pid, pid} <- [Port.info(port, :os_pid)],
      do: pid

IO.puts("READY #{System.pid()} #{shepherd}")
# A test failure closes stdin and lets this disposable VM quit as well.
IO.read(:line)
