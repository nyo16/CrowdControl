defmodule CrowdControl.StoreTest do
  # async: false — both stores are process-named singletons backed by a
  # globally-named table, and the DETS cases stop and restart that process.
  use ExUnit.Case, async: false

  alias CrowdControl.{Backend, Provider, Session, Store, TestHelpers}
  alias CrowdControl.Store.{DETS, ETS}

  # Overrides go first: Keyword.get/3 takes the leftmost match, so appending
  # them would let the defaults silently win.
  defp record(key, overrides \\ []) do
    Store.build(
      overrides ++
        [
          key: key,
          session_id: "cli-#{key}",
          backend: CrowdControl.Backend.Mock,
          handle: %{container: "c-#{key}"},
          byte_offset: 0,
          buffer: "",
          opts: [image: "alpine"]
        ]
    )
  end

  defp legacy_record(key) do
    provider = CrowdControl.Provider.Compose
    backend = CrowdControl.Backend.Sandboxd

    config = [
      oauth_token: "SECRET-oauth",
      custom_provider: %{
        "api_key" => "SECRET-key",
        "headers" => %{"x-gateway" => "SECRET-header"}
      },
      image: "sandbox"
    ]

    handle =
      struct!(backend,
        provider: provider,
        provider_handle: struct!(provider, config: config),
        config: config
      )

    opts = [backend: {backend, provider: {provider, config}}]

    dirty =
      record(key, opts: opts, backend: backend, handle: handle, byte_offset: 71, buffer: "half")

    safe = []

    clean = %{
      dirty
      | opts: [backend: {backend, provider: {provider, safe}}],
        handle: %{
          handle
          | config: safe,
            provider_handle: %{handle.provider_handle | config: safe}
        }
    }

    {dirty, clean}
  end

  # One suite, both implementations. A store that passes here is substitutable;
  # that substitutability is the entire point of the behaviour.
  for store <- [ETS, DETS] do
    describe "#{inspect(store)}" do
      @store store

      setup do
        if @store == DETS do
          path =
            Path.join(
              System.tmp_dir!(),
              "cc_store_test_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}.dets"
            )

          start_supervised!({DETS, path: path})
          on_exit(fn -> File.rm(path) end)
          {:ok, path: path}
        else
          :ok
        end
      end

      setup do
        keys = Enum.map(@store.all(), & &1.key)
        on_exit(fn -> Enum.each(keys, &@store.delete/1) end)
        :ok
      end

      test "put/1 then get/1 round-trips the record" do
        rec = record("a1")
        assert :ok = @store.put("a1", rec)
        assert {:ok, ^rec} = @store.get("a1")
      end

      test "get/1 returns :error for an unknown key" do
        assert :error = @store.get("does-not-exist")
      end

      test "put/1 replaces an existing record" do
        assert :ok = @store.put("a2", record("a2", byte_offset: 10))
        assert :ok = @store.put("a2", record("a2", byte_offset: 99))

        assert {:ok, %{byte_offset: 99}} = @store.get("a2")
        assert Enum.count(@store.all(), &(&1.key == "a2")) == 1
      end

      test "delete/1 removes the record and is safe on an absent key" do
        assert :ok = @store.put("a3", record("a3"))
        assert :ok = @store.delete("a3")
        assert :error = @store.get("a3")

        assert :ok = @store.delete("a3")
        assert :ok = @store.delete("never-existed")
      end

      test "all/0 returns every record" do
        for k <- ~w(b1 b2 b3), do: @store.put(k, record(k))

        keys = @store.all() |> Enum.map(& &1.key) |> Enum.sort()
        assert ~w(b1 b2 b3) -- keys == []
      end

      test "round-trips a cursor that splits a line mid-token" do
        # The reason the store exists: byte_offset and buffer must come back
        # exactly, or resume duplicates or drops bytes.
        rec = record("cursor", byte_offset: 14, buffer: "GOT:")
        assert :ok = @store.put("cursor", rec)

        assert {:ok, %{byte_offset: 14, buffer: "GOT:"}} = @store.get("cursor")
      end

      test "handle survives a term_to_binary round-trip" do
        # Backends may store arbitrary terms, and DETS serializes them. A handle
        # that cannot round-trip is unreattachable after a node restart.
        rec = record("handle", [])
        assert :ok = @store.put("handle", rec)
        {:ok, got} = @store.get("handle")

        assert got.handle == :erlang.binary_to_term(:erlang.term_to_binary(got.handle))
      end

      test "build/1 stamps owner and updated_at" do
        rec = record("stamp")
        assert rec.owner == Store.owner_id()
        assert is_integer(rec.updated_at)
      end
    end
  end

  test "the first remote checkpoint has no OAuth or gateway credentials before the CLI responds" do
    mock = CrowdControl.Backend.Mock
    ctl = start_supervised!({mock, []})

    gateway = %{"base_url" => "https://gateway.test/v1", "api_key" => "SECRET-key"}

    opts = [
      agent: :omp,
      oauth_token: "SECRET-oauth",
      sandbox_agent_dir: true,
      backend: {mock, mock: ctl, custom_provider: gateway}
    ]

    pid = start_supervised!({Session, opts})
    key = :sys.get_state(pid).store_key
    on_exit(fn -> Store.delete(key) end)

    # Inspect the stored object, not Store.get/1's sanitized recovery view.
    assert [{^key, checkpoint}] = :ets.lookup(ETS.table(), key)
    assert checkpoint.session_id == nil
    assert Keyword.fetch!(checkpoint.opts, :backend) == {mock, mock: ctl}
    assert :binary.match(:erlang.term_to_binary(checkpoint), "SECRET-") == :nomatch
  end

  test "the raw first checkpoint drops nested transport credentials and launch data" do
    mock = Backend.Mock
    ctl = start_supervised!({mock, []})
    callback = {__MODULE__, :authorize, []}

    provider =
      {Provider.Gce,
       project: "project",
       zone: "zone-a",
       token_provider: {GcpCompute.TokenProvider.Static, "SECRET-static"},
       req_options: [headers: [{"authorization", "SECRET-req"}]],
       sandboxd_url: "https://example.test/download?signature=SECRET-signed",
       services: [
         %{name: "db", env: %{"KEY" => "SECRET-env"}, files: [%{content: "SECRET-file"}]}
       ]}

    opts = [
      backend: {mock, mock: ctl, provider: provider, can_use_tool: callback},
      kubeconfig: kubeconfig("https://cluster.test"),
      settings_json: ~s({"env":{"KEY":"SECRET-settings"}}),
      agent_env: %{"KEY" => "SECRET-agent"},
      idle_timeout: 45_000
    ]

    pid = start_supervised!({Session, opts})
    key = :sys.get_state(pid).store_key
    on_exit(fn -> Store.delete(key) end)

    assert [{^key, checkpoint}] = :ets.lookup(ETS.table(), key)
    refute :erlang.term_to_binary(checkpoint) =~ "SECRET-"
    assert checkpoint.opts[:can_use_tool] == callback
    assert checkpoint.opts[:idle_timeout] == 45_000
    assert {^mock, config} = checkpoint.opts[:backend]
    assert config[:mock] == ctl
    assert config[:provider] == {Provider.Gce, project: "project", zone: "zone-a"}
  end

  defp kubeconfig(url) do
    Kubereq.Kubeconfig.new!(
      current_context: "ctx",
      current_cluster: %{"server" => url},
      current_user: %{"token" => "SECRET-token", "client-key-data" => "SECRET-key"},
      current_namespace: "ns",
      contexts: [],
      clusters: [],
      users: []
    )
  end

  test "point and enumeration reads scrub a legacy record without rewriting a stale cursor" do
    key = Store.new_key()
    {dirty, clean} = legacy_record(key)
    on_exit(fn -> ETS.delete(key) end)
    :ok = ETS.put(key, dirty)

    assert {:ok, ^clean} = Store.get(key)
    assert Enum.find(Store.all(), &(&1.key == key)) == clean
    assert {:ok, ^dirty} = ETS.get(key)
  end

  test "migration removes launch options from each direct backend's stored handle" do
    for backend <- [CrowdControl.Backend.Docker, CrowdControl.Backend.Kubernetes] do
      handle = struct!(backend, config: [context: "keep", oauth_token: "SECRET-oauth"])
      rec = record("direct", backend: backend, handle: handle)
      assert Store.scrub_record(rec) == %{rec | opts: [], handle: %{handle | config: []}}
    end
  end

  test "migration leaves opaque plugin handles alone, even when they have a config field" do
    rec = record("opaque", handle: %{config: {:plugin, :opaque}}, opts: [oauth_token: "old"])
    assert Store.scrub_record(rec) == %{rec | opts: []}
  end

  describe "Store.DETS durability" do
    @tag :tmp_dir
    test "rejects a symlink without changing its target", %{tmp_dir: dir} do
      target = Path.join(dir, "other")
      path = Path.join(dir, "sessions.dets")
      File.write!(target, "untouched")
      File.chmod!(target, 0o640)
      File.ln_s!(target, path)

      assert {:error, {{:dets_open_failed, ^path, :not_regular}, _}} =
               start_supervised({DETS, path: path})

      assert mode(target) == 0o640
      assert File.read!(target) == "untouched"
    end

    @tag :tmp_dir
    test "only new directories are private and an existing table is locked down", %{tmp_dir: dir} do
      File.chmod!(dir, 0o750)
      path = Path.join(dir, "sessions.dets")
      start_supervised!({DETS, path: path})
      assert mode(dir) == 0o750
      assert mode(path) == 0o600
      :ok = stop_supervised(DETS)

      File.chmod!(path, 0o644)
      start_supervised!({DETS, path: path})
      assert mode(path) == 0o600
      :ok = stop_supervised(DETS)

      nested = Path.join(dir, "new/private/table.dets")
      start_supervised!({DETS, path: nested})
      assert mode(dir) == 0o750
      assert mode(Path.join(dir, "new")) == 0o700
      assert mode(Path.dirname(nested)) == 0o700
      assert mode(nested) == 0o600
    end

    @tag :tmp_dir
    test "migration keeps only the original targets, cursor and control state", %{tmp_dir: dir} do
      path = Path.join(dir, "old.dets")
      cluster = "https://original.test"
      endpoint = "https://compute.test"
      control = %{pending: %{}, turns: %{prompt_seq: 2, attributed: 1}, paused_remaining_ms: 150}

      opts = [
        token_provider: {GcpCompute.TokenProvider.Static, "SECRET-static"},
        req_options: [auth: {:bearer, "SECRET-bearer"}],
        agent_env: %{"KEY" => "SECRET-agent"},
        services: [%{name: "db", command: ["SECRET-command"], env: %{"PW" => "SECRET-env"}}],
        other_launch_data: "SECRET-unknown"
      ]

      kube = [kubeconfig: kubeconfig(cluster)] ++ opts

      pod =
        %Backend.Kubernetes{namespace: "ns", pod_name: "pod", config: kube}
        |> Map.delete(:cluster_id)

      gce = [project: "project", zone: "zone-a", base_url: endpoint] ++ opts

      vm = %{
        __struct__: Provider.Gce,
        config: gce,
        project: "project",
        zone: "zone-a",
        instance_name: "vm",
        owner: "worker",
        session_key: "vm",
        tunnel: self()
      }

      sandbox = %Backend.Sandboxd{
        provider: Provider.Gce,
        provider_handle: vm,
        endpoint: %Provider.Endpoint{base_url: "http://localhost", token: "SECRET-endpoint"},
        config: [provider: {Provider.Gce, gce}] ++ opts
      }

      {:ok, table} = :dets.open_file(make_ref(), file: to_charlist(path))

      for {key, backend, handle} <- [
            {"pod", Backend.Kubernetes, pod},
            {"vm", Backend.Sandboxd, sandbox}
          ] do
        old =
          record(key,
            backend: backend,
            handle: handle,
            opts: [backend: {backend, handle.config}, timeout: 42] ++ opts,
            control: control,
            owner: "worker",
            byte_offset: 57,
            buffer: "partial"
          )

        :ok = :dets.insert(table, {key, old})
      end

      :ok = :dets.close(table)
      start_supervised!({DETS, path: path})

      for key <- ["pod", "vm"] do
        assert [{^key, stored}] = :dets.lookup(DETS.table(), key)
        refute :erlang.term_to_binary(stored) =~ "SECRET-"
        assert %{owner: "worker", control: ^control, byte_offset: 57, buffer: "partial"} = stored
        assert stored.opts[:timeout] == 42
        assert Store.scrub_record(stored) == stored
      end

      {:ok, %{handle: pod}} = DETS.get("pod")
      assert pod.cluster_id == :crypto.hash(:sha256, cluster)
      assert pod.namespace == "ns"
      assert pod.pod_name == "pod"

      fresh = [kubeconfig: kubeconfig("https://different.test")]

      assert {:error, {:k8s, :target_mismatch}} =
               Backend.Kubernetes.reattach(%{pod | config: fresh}, %{})

      {:ok, %{handle: sandbox}} = DETS.get("vm")
      assert sandbox.endpoint == nil

      assert %{project: "project", zone: "zone-a", instance_name: "vm", config: [], tunnel: nil} =
               sandbox.provider_handle

      assert sandbox.provider_handle.api_endpoint_id == :crypto.hash(:sha256, endpoint)
    end

    @tag :tmp_dir
    test "opening an old file rewrites its records without losing recovery state", %{tmp_dir: dir} do
      path = Path.join(dir, "legacy.dets") |> to_charlist()
      {dirty, clean} = legacy_record("legacy")
      {:ok, table} = :dets.open_file(make_ref(), file: path)
      :ok = :dets.insert(table, {"legacy", dirty})
      :ok = :dets.close(table)

      start_supervised!({DETS, path: to_string(path)})
      assert {:ok, ^clean} = DETS.get("legacy")
      :ok = stop_supervised(DETS)

      {:ok, table} = :dets.open_file(path)
      assert [{"legacy", ^clean}] = :dets.lookup(table, "legacy")
      :ok = :dets.close(table)
    end

    test "records survive a close and reopen cycle" do
      path =
        Path.join(
          System.tmp_dir!(),
          "cc_dets_reopen_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}.dets"
        )

      on_exit(fn -> File.rm(path) end)

      pid = start_supervised!({DETS, path: path})
      assert :ok = DETS.put("survivor", record("survivor", byte_offset: 4_096, buffer: "half-"))
      assert {:ok, _} = DETS.get("survivor")

      # Stop the owning process, which closes the table -- the node-restart
      # analogue.
      :ok = stop_supervised(:"Elixir.CrowdControl.Store.DETS")
      refute Process.alive?(pid)

      start_supervised!({DETS, path: path})

      assert {:ok, %{byte_offset: 4_096, buffer: "half-"}} = DETS.get("survivor")
      assert :ok = DETS.delete("survivor")
    end

    test "writes are synced, so the file is non-empty immediately after put/2" do
      path =
        Path.join(
          System.tmp_dir!(),
          "cc_dets_sync_#{:crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)}.dets"
        )

      on_exit(fn -> File.rm(path) end)

      start_supervised!({DETS, path: path})
      :ok = DETS.put("synced", record("synced"))

      assert {:ok, %File.Stat{size: size}} = File.stat(path)
      assert size > 0
      DETS.delete("synced")
    end
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  describe "Backend.Local writes nothing" do
    test "a full local session lifecycle leaves zero records" do
      before = length(Store.all())

      {:ok, pid} =
        Session.start_link(
          executable: TestHelpers.fake_cli_path(),
          timeout: 10_000
        )

      Session.subscribe(pid)
      :ok = Session.send_prompt(pid, "hi")
      assert_receive {:crowd_control, ^pid, {:result, _, _}}, 5_000

      # Local is not reattachable, so Session skips persistence entirely rather
      # than writing a record per stdout chunk.
      assert length(Store.all()) == before

      TestHelpers.stop_session(pid)
    end

    test "Session marks itself non-persisting for Backend.Local" do
      {:ok, pid} =
        Session.start_link(executable: TestHelpers.fake_cli_path(), timeout: 10_000)

      state = :sys.get_state(pid)
      refute state.persist?
      assert is_binary(state.store_key)

      TestHelpers.stop_session(pid)
    end
  end

  describe "resolve/0" do
    test "defaults to Store.ETS" do
      assert {ETS, []} = Store.resolve()
    end

    test "accepts a {module, opts} tuple" do
      Application.put_env(:crowd_control, :store, {DETS, path: "/tmp/x.dets"})
      on_exit(fn -> Application.delete_env(:crowd_control, :store) end)

      assert {DETS, [path: "/tmp/x.dets"]} = Store.resolve()
    end

    test "rejects a non-module" do
      Application.put_env(:crowd_control, :store, "nope")
      on_exit(fn -> Application.delete_env(:crowd_control, :store) end)

      assert_raise ArgumentError, ~r/must be a module/, fn -> Store.resolve() end
    end
  end

  describe "owner_id/0" do
    test "defaults to the node name" do
      assert Store.owner_id() == to_string(node())
    end

    test "is configurable" do
      Application.put_env(:crowd_control, :owner_id, "prod-worker-1")
      on_exit(fn -> Application.delete_env(:crowd_control, :owner_id) end)

      assert Store.owner_id() == "prod-worker-1"
    end

    test "rejects a non-binary" do
      Application.put_env(:crowd_control, :owner_id, :atom_id)
      on_exit(fn -> Application.delete_env(:crowd_control, :owner_id) end)

      assert_raise ArgumentError, ~r/must be a binary/, fn -> Store.owner_id() end
    end
  end

  describe "new_key/0" do
    test "mints distinct hex keys" do
      keys = for _ <- 1..100, do: Store.new_key()

      assert length(Enum.uniq(keys)) == 100
      assert Enum.all?(keys, &(&1 =~ ~r/\A[0-9a-f]{32}\z/))
    end
  end
end
