defmodule CrowdControl.CleanupTest do
  # The store selection and DETS table are global. Each case gets a private file.
  use ExUnit.Case, async: false

  alias CrowdControl.Backend.{Docker, Mock}
  alias CrowdControl.{Reaper, Session, Store}
  alias CrowdControl.Store.DETS

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "sessions.dets")
    previous = Application.fetch_env(:crowd_control, :store)
    start_supervised!({DETS, path: path})
    Application.put_env(:crowd_control, :store, DETS)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:crowd_control, :store, value)
        :error -> Application.delete_env(:crowd_control, :store)
      end
    end)

    %{path: path}
  end

  test "stop reports failure and a stale snapshot cannot reattach the running sandbox" do
    ctl = start_supervised!({Mock, fail: %{destroy: :busy}})
    pid = start_supervised!({Session, backend: {Mock, mock: ctl}})
    [record] = Store.all()
    Mock.set_live(ctl, [record.handle])

    assert {:error, {:cleanup_failed, :busy}} = Session.stop(pid)
    assert {:ok, %{cleanup_pending: true}} = Store.get(record.key)
    assert :ignore = Session.start_reattached(record)
    assert %{reattached: 0, failed: 1, pruned: 0} = sweep({Mock, mock: ctl})
    refute :reattach in Mock.calls(ctl)
    assert {:ok, %{cleanup_pending: true}} = Store.get(record.key)
  end

  test "EOF releases the cleanup claim even when the session stays available for history" do
    ctl = start_supervised!({Mock, fail: %{destroy: :busy}})
    pid = start_supervised!({Session, backend: {Mock, mock: ctl}})
    :ok = Session.subscribe(pid)
    Mock.push_events(ctl, [:eof])

    assert_receive {:crowd_control, ^pid, {:error, :cleanup_failed}}, 1_000
    assert_receive {:crowd_control, ^pid, {:exit, 0}}, 1_000
    assert %{failed: 1, pruned: 0} = sweep({Mock, mock: ctl})
    assert Session.get_status(pid) == :completed
    assert {:error, {:cleanup_failed, :busy}} = Session.stop(pid)
    assert Enum.count(Mock.calls(ctl), &(&1 == :destroy)) == 2
  end

  test "failure before the first checkpoint preserves both the startup error and cleanup intent" do
    Process.flag(:trap_exit, true)
    ctl = start_supervised!({Mock, fail: %{exec: :bad_command, destroy: :busy}})
    assert {:error, :bad_command} = Session.start_link(backend: {Mock, mock: ctl})
    assert [%{cleanup_pending: true, key: key, handle: %{session_key: key}}] = Store.all()
  end

  test "a stale cleanup survives restart, cannot cross inventories, and retries even if live", %{
    path: path
  } do
    key = Store.new_key()
    host = "http://daemon-a"

    handle = %Docker{
      container_id: "original",
      owner: Store.owner_id(),
      session_key: key,
      daemon_id: Docker.API.daemon_id(docker_host: host)
    }

    :ok = Store.put(key, Store.build(key: key, backend: Docker, handle: handle))
    assert %{failed: 1, pruned: 0} = sweep(docker(host, key, [], 503))
    assert_received {:delete, "/containers/original", {:ok, %{cleanup_pending: true}}}

    :ok = stop_supervised(DETS)
    start_supervised!({DETS, path: path})
    assert {:ok, %{cleanup_pending: true, handle: ^handle}} = DETS.get(key)

    # A reused label on another host or a duplicate key is not authority.
    assert %{pruned: 0, reattached: 0} = sweep(docker("http://daemon-b", key, ["other"], 204))
    assert %{pruned: 0, reattached: 0} = sweep(docker(host, key, ["original", "duplicate"], 204))
    refute_received {:delete, _, _}

    assert %{pruned: 1, failed: 0, reattached: 0} = sweep(docker(host, key, ["original"], 204))
    assert_received {:delete, "/containers/original", {:ok, %{cleanup_pending: true}}}
    assert :error = Store.get(key)
  end

  test "an orphan with an interrupted delete can disappear from discovery before a retry" do
    key = Store.new_key()
    host = "http://daemon-a"
    assert %{destroyed: 0, failed: 1} = sweep(docker(host, key, ["orphan"], :disconnect))
    assert_received {:delete, "/containers/orphan", {:ok, %{cleanup_pending: true}}}
    assert %{pruned: 1, failed: 0} = sweep(docker(host, key, [], 404))
    assert_received {:delete, "/containers/orphan", {:ok, %{cleanup_pending: true}}}
    assert :error = Store.get(key)
  end

  defp sweep(backend) do
    reaper =
      start_supervised!(
        {Reaper, name: nil, backends: [backend], sweep_interval: 0, sweep_on_boot: false},
        id: make_ref()
      )

    Reaper.sweep(reaper)
  end

  defp docker(host, key, ids, status) do
    labels = %{
      "crowd_control.session" => key,
      "crowd_control.owner" => Store.owner_id(),
      "crowd_control.created_at" => "0"
    }

    test = self()

    adapter = fn req ->
      case {req.method, req.url.path} do
        {:get, "/containers/json"} ->
          containers = Enum.map(ids, &%{"Id" => &1, "Labels" => labels})
          {req, Req.Response.new(status: 200, body: containers)}

        {:get, "/containers/orphan/json"} ->
          {req, Req.Response.new(status: 200, body: %{"Config" => %{"Labels" => labels}})}

        {:delete, path} ->
          send(test, {:delete, path, DETS.get(key)})
          delete_response(req, status)
      end
    end

    {Docker, docker_host: host, req_adapter: adapter}
  end

  defp delete_response(_req, :disconnect), do: exit(:disconnected)
  defp delete_response(req, status), do: {req, Req.Response.new(status: status, body: "")}
end
