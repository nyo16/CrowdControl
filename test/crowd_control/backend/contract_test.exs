defmodule CrowdControl.Backend.ContractTest do
  use ExUnit.Case, async: true

  alias CrowdControl.{Backend, Provider, Store, TestHelpers}
  alias CrowdControl.Backend.{Docker, Kubernetes, Local, Sandboxd}
  alias CrowdControl.Backend.Sandboxd.API
  alias CrowdControl.Test.K8sLive

  @moduletag :tmp_dir
  @moduletag timeout: 120_000

  # Keep a live command waiting for input at each checkpoint. Neither a prompt
  # nor an HTTP/socket chunk is a record boundary in the reader contract.
  @cli ~S"""
  printf '%s' "$MARKER"
  while IFS= read -r line; do
    if [ "$line" = stop ]; then exit 23; fi
    printf '%s\n' "$line"
  done
  """

  for {backend, tag} <- [
        {Local, :local},
        {Docker, :docker},
        {Kubernetes, :k8s},
        {Sandboxd, :sandboxd_release}
      ] do
    @tag tag
    test "#{inspect(backend)} lifecycle, reader and recovery contract", %{tmp_dir: dir} do
      lifecycle(unquote(backend), dir)
    end
  end

  defp lifecycle(backend, dir) do
    key = Store.new_key()
    owner = "cc-contract-" <> key
    opts = [owner: owner, session_key: key, max_inflight_bytes: 1]
    opts = opts ++ options(backend, opts, dir)

    assert {:ok, sandbox} = backend.provision(opts)
    on_exit(fn -> backend.destroy(sandbox) end)
    assert {:ok, handle} = backend.exec(sandbox, "/bin/sh", ["-c", @cli], %{"MARKER" => "!"})
    assert backend.alive?(handle)
    assert :timeout = backend.await_exit(handle, 10)
    assert Backend.reattachable?(backend) == (backend != Local)
    assert Backend.reader_acks?(backend)

    reader = start_reader(backend, handle, Backend.new_cursor())
    assert_receive {:"$gen_cast", {:stdout_data, "!"}}, 15_000
    assert :ok = backend.write(handle, "λtail\n")

    # Exactly one byte was available when the watermark was reached.
    # The next write must not get through until that byte is acknowledged.
    if backend == Sandboxd, do: assert_captured(handle, byte_size("!λtail\n"))
    refute_receive {:"$gen_cast", _}, 1_200
    send(reader, {:cc_ack, 1})
    expect_bytes(reader, "λtail\n")

    {handle, reader} =
      if Backend.reattachable?(backend) do
        assert {:ok, [%{session_key: ^key, owner: ^owner} = live], match} =
                 Backend.list_inventory(backend, opts)

        assert {:ok, []} = backend.list_live(Keyword.put(opts, :owner, "other-" <> key))

        # The reaper checks the stored identity, then reconnects using the
        # live inventory's credentials, never the process's default cluster.
        case match.(checkpoint(backend, handle)) do
          :live_only -> assert backend == Sandboxd
          {:ok, recovered} -> assert %{session_key: ^key, owner: ^owner} = recovered
        end

        resume(backend, handle, reader, live)
      else
        assert {:ok, []} = backend.list_live(opts)
        assert {:error, :not_supported} = backend.reattach(handle, Backend.new_cursor())
        {handle, reader}
      end

    assert :ok = backend.write(handle, "last\n")
    expect_bytes(reader, "last\n")
    monitor = Process.monitor(reader)
    assert :ok = backend.write(handle, "stop\n")
    assert_receive {:"$gen_cast", :eof}, 30_000
    assert_receive {:DOWN, ^monitor, :process, ^reader, :normal}, 5_000
    refute_received {:"$gen_cast", _}
    TestHelpers.wait_until(fn -> backend.await_exit(handle, 100) == {:ok, 23} end, 15_000, 100)
    assert :ok = backend.destroy(handle)
    assert :ok = backend.destroy(handle)
    TestHelpers.wait_until(fn -> not backend.alive?(handle) end, 15_000, 100)
  end

  defp start_reader(backend, handle, cursor) do
    assert {:ok, reader} = backend.start_reader(handle, self(), cursor)
    assert reader in elem(Process.info(self(), :links), 1)
    reader
  end

  defp expect_bytes(_reader, ""), do: :ok

  defp expect_bytes(reader, expected) do
    assert_receive {:"$gen_cast", message}, 15_000
    assert {:stdout_data, chunk} = message
    size = byte_size(chunk)
    assert size > 0
    assert <<^chunk::binary-size(^size), rest::binary>> = expected
    send(reader, {:cc_ack, size})
    expect_bytes(reader, rest)
  end

  defp resume(backend, handle, reader, live) do
    monitor = Process.monitor(reader)
    Process.unlink(reader)
    Process.exit(reader, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^reader, :killed}, 5_000

    # The checkpoint falls inside a UTF-8 codepoint. The reader must consume
    # only the byte offset; the caller, not the reader, owns the line buffer.
    <<prefix::binary-size(2), tail::binary>> = "!λtail\n"
    cursor = %{byte_offset: byte_size(prefix), buffer: prefix}
    assert :ok = backend.write(handle, "offline\n")
    assert {:ok, restored} = backend.reattach(live, cursor)
    reader = start_reader(backend, restored, cursor)
    expect_bytes(reader, tail <> "offline\n")
    {restored, reader}
  end

  defp checkpoint(backend, handle) do
    scrubbed = Backend.scrub(backend, handle)
    encoded = :erlang.term_to_binary(scrubbed)
    refute String.contains?(encoded, Provider.token(handle.session_key))
    assert Backend.scrub(backend, scrubbed) == scrubbed
    :erlang.binary_to_term(encoded, [:safe])
  end

  # Exercise real inventory reconstruction and matching in the ordinary suite,
  # including the provider boundary. Only the HTTP response is supplied here.
  @owner "contract-owner"
  @key "0123456789abcdef0123456789abcdef"

  for backend <- [Docker, Kubernetes, Sandboxd] do
    test "#{inspect(backend)} scopes inventory and keeps recovery local to the original target" do
      backend = unquote(backend)
      secret = "contract-secret-" <> Store.new_key()
      opts = [owner: @owner, api_key: secret]
      source = opts ++ inventory(backend, "https://one.invalid")
      other = opts ++ inventory(backend, "https://two.invalid")

      assert {:ok, [live], match} = Backend.list_inventory(backend, source)
      assert %{owner: @owner, session_key: @key} = live
      assert :binary.match(:erlang.term_to_binary(live), secret) != :nomatch

      saved = checkpoint(backend, live)
      assert :nomatch = :binary.match(:erlang.term_to_binary(saved), secret)
      assert {:ok, %{owner: @owner, session_key: @key}} = match.(saved)

      # The other daemon/cluster even lists the same session key.
      assert {:ok, [%{session_key: @key}], foreign} = Backend.list_inventory(backend, other)
      assert :skip = foreign.(saved)
    end
  end

  defp inventory(Kubernetes, url) do
    kubeconfig =
      Kubereq.Kubeconfig.new!(
        current_context: "test",
        current_cluster: %{"server" => url},
        current_user: %{},
        current_namespace: "ns",
        contexts: [],
        clusters: [],
        users: []
      )

    adapter = fn req ->
      selector = URI.decode_query(req.url.query)["labelSelector"]

      assert "crowd_control.owner_hash=#{Kubernetes.owner_label(@owner)}" in String.split(
               selector,
               ","
             )

      pod = %{
        "metadata" => %{
          "name" => "cc-" <> @key,
          "namespace" => "ns",
          "annotations" => %{"crowd_control.owner" => @owner},
          "labels" => %{"crowd_control.session" => @key}
        },
        "status" => %{"phase" => "Running"}
      }

      {req, Req.Response.new(status: 200, body: %{"items" => [pod]})}
    end

    [kubeconfig: kubeconfig, req_adapter: adapter]
  end

  defp inventory(Sandboxd, url), do: [provider: Provider.Docker] ++ inventory(Docker, url)

  defp inventory(Docker, url) do
    adapter = fn req ->
      filters = req.url.query |> URI.decode_query() |> Map.fetch!("filters") |> JSON.decode!()
      assert "crowd_control.owner=#{@owner}" in filters["label"]
      labels = %{"crowd_control.owner" => @owner, "crowd_control.session" => @key}
      {req, Req.Response.new(status: 200, body: [%{"Id" => "contract", "Labels" => labels}])}
    end

    [docker_host: url, req_adapter: adapter]
  end

  defp options(Local, _, _), do: []
  defp options(Docker, _, _), do: [image: "alpine:latest", network_mode: "none"]

  defp options(Kubernetes, _, _) do
    [
      image: "busybox:1.36",
      network: :unrestricted,
      kubeconfig: K8sLive.kubeconfig()
    ]
  end

  defp options(Sandboxd, opts, dir) do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    target = %{port: port, owner: opts[:owner], session_key: opts[:session_key]}
    bin = System.fetch_env!("CC_SANDBOXD_BIN")

    env = %{
      "CC_SANDBOXD_BIND" => "127.0.0.1",
      "CC_SANDBOXD_PORT" => to_string(port),
      "CC_SANDBOXD_TOKEN" => Provider.token(target.session_key),
      "CC_SANDBOXD_CAPTURE" => Path.join(dir, "capture")
    }

    assert {:ok, local} = Local.provision([])
    assert {:ok, daemon} = Local.exec(local, bin, ["start"], env)
    on_exit(fn -> Local.destroy(daemon) end)
    endpoint = __MODULE__.Loopback.endpoint(target)
    assert :ok = API.await_health(endpoint, 15_000)
    assert {:error, {:sandboxd, :unauthorized}} = API.status(%{endpoint | token: "wrong"})
    assert {:ok, %{started: false, alive: false, bytes: 0}} = API.status(endpoint)
    [provider: {__MODULE__.Loopback, target: target}, max_stream_bytes: 1024]
  end

  defp assert_captured(handle, bytes) do
    assert {:error, {:sandboxd, :already_executed}} = Sandboxd.exec(handle, "/bin/false", [], %{})

    TestHelpers.wait_until(fn ->
      match?({:ok, %{alive: true, started: true, bytes: ^bytes}}, API.status(handle.endpoint))
    end)
  end

  # Only the substrate is test-specific. Acquisition, reconnect and shutdown
  # use the real client and a fresh executable from the release tarball.
  defmodule Loopback do
    @behaviour CrowdControl.Provider

    @impl true
    def acquire(opts), do: reconnect(opts[:target])

    @impl true
    def reconnect(target) do
      endpoint = endpoint(target)
      with :ok <- API.health(endpoint), do: {:ok, target, endpoint}
    end

    @impl true
    def release(target), do: API.shutdown(endpoint(target))

    @impl true
    def list_live(opts) do
      target = opts[:target]

      if opts[:owner] == target.owner and API.health(endpoint(target)) == :ok,
        do: {:ok, [target]},
        else: {:ok, []}
    end

    def endpoint(target) do
      %Provider.Endpoint{
        base_url: "http://127.0.0.1:#{target.port}",
        token: Provider.token(target.session_key)
      }
    end
  end
end
