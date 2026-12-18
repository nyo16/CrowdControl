defmodule CrowdControl.Backend.Docker.API do
  @moduledoc """
  Thin HTTP layer over the Docker Engine API.

  Handles transport selection (Unix socket or TCP), JSON encoding, and error
  normalization. Nothing here knows what CrowdControl uses Docker *for* — that
  is `CrowdControl.Backend.Docker`'s job.

  ## Error normalization

  Every function returns `{:ok, term}` or `{:error, reason}`. Transport failures
  (`%Req.TransportError{}`), non-2xx statuses, and timeouts are all flattened
  into `{:error, {:docker, reason}}` shapes here, so that by the time a failure
  reaches `CrowdControl.Session` it looks like every other backend failure. See
  `CrowdControl.Backend.safe/2` for why that normalization belongs in the
  backend rather than in the session.
  """

  # :req is an optional dependency, so this module must still COMPILE without
  # it -- hence no `%Req.Response{}` struct patterns anywhere below (struct
  # expansion needs the module at compile time; plain map patterns do not).
  # CrowdControl.Backend.Docker.provision/1 raises a clear message at runtime if
  # Req is genuinely missing.
  @compile {:no_warn_undefined, Req}

  alias CrowdControl.ReqAdapter

  @default_host "unix:///var/run/docker.sock"
  @default_timeout 30_000

  @typedoc "Docker connection config: `:docker_host`, `:timeout`."
  @type config :: keyword()

  @doc """
  Build Req options for the configured Docker host.

  Accepts `unix://<path>`, `http://host:port`, and `tcp://host:port`.

      iex> CrowdControl.Backend.Docker.API.transport("unix:///var/run/docker.sock")
      {:ok, [base_url: "http://localhost", unix_socket: "/var/run/docker.sock"]}

      iex> CrowdControl.Backend.Docker.API.transport("tcp://10.0.0.5:2375")
      {:ok, [base_url: "http://10.0.0.5:2375"]}
  """
  @spec transport(String.t()) :: {:ok, keyword()} | {:error, term()}
  def transport("unix://" <> path) when byte_size(path) > 0 do
    {:ok, [base_url: "http://localhost", unix_socket: path]}
  end

  def transport("tcp://" <> hostport), do: {:ok, [base_url: "http://" <> hostport]}
  def transport("http://" <> _ = url), do: {:ok, [base_url: url]}
  def transport("https://" <> _ = url), do: {:ok, [base_url: url]}
  def transport(other), do: {:error, {:docker, {:bad_host, other}}}

  @doc "The configured Docker host, defaulting to the standard Unix socket."
  @spec host(config()) :: String.t()
  def host(config) do
    config[:docker_host] || config[:resolved_docker_host] ||
      Application.get_env(:crowd_control, :docker_host) || @default_host
  end

  @doc false
  def pin_host(opts) do
    if opts[:docker_host], do: opts, else: Keyword.put(opts, :resolved_docker_host, host(opts))
  end

  @doc false
  def scrub_handle(handle) do
    opts = handle.config
    saved = Map.get(handle, :daemon_id) || explicit_daemon_id(opts[:docker_host])
    config = Keyword.take(opts, [:timeout, :write_timeout, :max_inflight_bytes, :ready_timeout])

    # Preserve plain explicit addresses for direct reconnect. Never retain a
    # resolved application default, URL credentials, query, or signed path.
    config =
      if plain_address?(opts[:docker_host]) do
        Keyword.put(config, :docker_host, opts[:docker_host])
      else
        config
      end

    Map.put(%{handle | config: config}, :daemon_id, saved)
  end

  defp plain_address?(host) when is_binary(host) do
    case URI.parse(host) do
      %{userinfo: nil, query: nil, fragment: nil, scheme: "unix"} -> true
      %{userinfo: nil, query: nil, fragment: nil, path: path} when path in [nil, "/"] -> true
      _ -> false
    end
  end

  defp plain_address?(_), do: false

  @doc false
  def pin_recovery_host(handle) do
    opts = pin_host(handle.config)
    saved = Map.get(handle, :daemon_id)

    if is_nil(saved) or saved == daemon_id(opts),
      do: {:ok, %{handle | config: opts}},
      else: {:error, {:docker, :target_mismatch}}
  end

  @doc false
  def daemon_id(opts), do: :crypto.hash(:sha256, host(opts))

  @doc false
  def list_inventory(module, opts) do
    opts = pin_host(opts)
    id = daemon_id(opts)

    with {:ok, live} <- module.list_live(opts) do
      {:ok, live,
       fn
         %{__struct__: ^module} = handle -> recovery_handle(handle, id, opts)
         _unknown -> :skip
       end}
    end
  end

  defp recovery_handle(handle, id, opts) do
    # Older handles can prove where they came from only if the caller supplied
    # the daemon explicitly. Today's application default is not that evidence.
    saved = Map.get(handle, :daemon_id) || explicit_daemon_id(handle.config[:docker_host])

    cond do
      is_nil(saved) -> :live_only
      saved == id -> {:ok, %{handle | config: opts}}
      true -> :skip
    end
  end

  defp explicit_daemon_id(host) when is_binary(host), do: :crypto.hash(:sha256, host)
  defp explicit_daemon_id(_), do: nil

  @doc """
  Issue a request, returning the decoded body on 2xx.

  `opts` are merged into the Req call, so `:json`, `:params`, and `:into` all
  work as usual.
  """
  @spec request(config(), atom(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def request(config, method, path, opts \\ []) do
    with {:ok, base} <- base_options(config, method, path) do
      base
      |> Keyword.merge(decode_body: true)
      |> Keyword.merge(opts)
      |> ReqAdapter.new()
      |> Req.request()
      |> normalize()
    end
  end

  @doc """
  Like `request/4` but returns the raw `Req.Response` rather than the body.

  Needed for streaming (`into: :self`), where the caller must keep the response
  struct in order to call `Req.parse_message/2` and
  `Req.cancel_async_response/1`.
  """
  @spec stream(config(), atom(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def stream(config, method, path, opts \\ []) do
    with {:ok, base} <- base_options(config, method, path) do
      result = base |> Keyword.merge(opts) |> ReqAdapter.new() |> Req.request()

      case result do
        {:ok, %{status: status} = resp} when status in 200..299 ->
          {:ok, resp}

        {:ok, %{status: status, body: body}} ->
          {:error, {:docker, {:http_status, status, summarize(body)}}}

        {:error, reason} ->
          {:error, {:docker, transport_reason(reason)}}
      end
    end
  end

  @doc """
  The daemon's Engine version as `{major, minor, patch}` (`GET /version`).

  Cached per `docker_host` in `:persistent_term`, the same trade as the
  Kubernetes enforcement probe: a daemon does not change version under a live
  VM often enough to pay a round trip per acquire, and a VM restart re-reading
  it once is the correct cost. Only a parsed answer is cached; a failed or
  unparseable one is returned and asked again next time.
  """
  @spec server_version(config()) ::
          {:ok, {non_neg_integer(), non_neg_integer(), non_neg_integer()}} | {:error, term()}
  def server_version(config) do
    key = {__MODULE__, :server_version, host(config)}

    case :persistent_term.get(key, nil) do
      nil ->
        with {:ok, body} <- request(config, :get, "/version"),
             {:ok, version} <- parse_version(body) do
          :persistent_term.put(key, version)
          {:ok, version}
        end

      version ->
        {:ok, version}
    end
  end

  @doc """
  An image's Id and default user (`GET /images/{name}/json`: `Id`,
  `Config.User`).

  `user: ""` — Docker's answer for an image that sets no `USER` — means root.
  An image the daemon does not have is `{:error, {:docker, {:not_found, _}}}`.

  The name goes into the path unencoded: the Engine API routes
  `repo/name:tag`, `name@sha256:…` and `repo/name:tag@sha256:…` as raw path
  segments (checked against a live daemon). Callers pass a reference that
  passed `CrowdControl.Service`'s image-reference check, so no `?`, `#` or
  whitespace, and no `..` path segment, can reach the path. A tag such as
  `1..2` is valid.
  """
  @spec image_inspect(config(), String.t()) ::
          {:ok, %{id: String.t(), user: String.t()}} | {:error, term()}
  def image_inspect(config, image) when is_binary(image) do
    path = "/images/#{image}/json"

    with {:ok, body} <- request(config, :get, path) do
      case body do
        %{"Id" => id} when is_binary(id) -> {:ok, %{id: id, user: default_user(body)}}
        _other -> {:error, {:docker, {:unexpected_body, path}}}
      end
    end
  end

  # No `Config`, or a null `User`: Docker sets neither for an image built
  # without a `USER`, so this is the same root default as `""`.
  defp default_user(%{"Config" => %{"User" => user}}) when is_binary(user), do: user
  defp default_user(_body), do: ""

  @doc false
  # Public so the table of real-world version strings is assertable without a
  # daemon: "26.1.4", "25.0.5-ce", "28.0.0-rc.1", and the patch-less "27.1".
  @spec parse_version(term()) ::
          {:ok, {non_neg_integer(), non_neg_integer(), non_neg_integer()}} | {:error, term()}
  def parse_version(%{"Version" => version}) when is_binary(version) do
    case Regex.run(~r/^v?(\d+)\.(\d+)(?:\.(\d+))?/, version) do
      [_, major, minor, patch] -> {:ok, {int(major), int(minor), int(patch)}}
      [_, major, minor] -> {:ok, {int(major), int(minor), 0}}
      nil -> {:error, {:docker, {:unparseable_version, String.slice(version, 0, 64)}}}
    end
  end

  def parse_version(_body), do: {:error, {:docker, {:unparseable_version, nil}}}

  defp int(digits), do: String.to_integer(digits)

  # `:req_adapter` is a test seam, threaded in exactly as
  # CrowdControl.Backend.Kubernetes.API does it: a hermetic test supplies a
  # function that answers Engine API calls, and needs no daemon, no container,
  # and no socket. Nothing in production sets it. It stays a function this far
  # and becomes a module adapter in `ReqAdapter.new/1` above — see
  # CrowdControl.ReqAdapter.
  defp base_options(config, method, path) do
    with {:ok, transport} <- transport(host(config)) do
      options =
        Keyword.merge(transport,
          method: method,
          url: path,
          receive_timeout: config[:timeout] || @default_timeout,
          retry: false
        )

      {:ok, Keyword.merge(options, ReqAdapter.req_options(config[:req_adapter]))}
    end
  end

  # --- Private ---

  defp normalize({:ok, %{status: status, body: body}}) when status in 200..299 do
    {:ok, body}
  end

  defp normalize({:ok, %{status: 404, body: body}}) do
    {:error, {:docker, {:not_found, summarize(body)}}}
  end

  defp normalize({:ok, %{status: status, body: body}}) do
    {:error, {:docker, {:http_status, status, summarize(body)}}}
  end

  defp normalize({:error, reason}), do: {:error, {:docker, transport_reason(reason)}}

  # Remote backends fail in shapes a local subprocess never does. Flattening
  # them here is what lets Session keep a single failure vocabulary.
  #
  # Matched via __struct__ rather than a struct pattern so this module still
  # compiles when the optional :req dependency is absent -- the module names are
  # plain atoms in a guard, which needs nothing loaded.
  #
  # There is deliberately no catch-all clause. `Req.request/1` is spec'd
  # `{:ok, Req.Response.t()} | {:error, Exception.t()}`, so the second clause
  # already covers every value that can reach here; a third would be dead code
  # (dialyzer on OTP 27 flags it as pattern_match_cov, though OTP 29 does not).
  defp transport_reason(%{__struct__: struct, reason: reason})
       when struct in [Req.TransportError, Mint.TransportError],
       do: {:transport, reason}

  defp transport_reason(exception), do: {:exception, Exception.message(exception)}

  # Docker error bodies are `{"message": "..."}`. Keep them short: they end up
  # in crash reports and must never carry a large response payload -- or an
  # echoed secret -- into the logs.
  defp summarize(%{"message" => message}) when is_binary(message),
    do: String.slice(message, 0, 200)

  defp summarize(body) when is_binary(body), do: String.slice(body, 0, 200)
  defp summarize(_), do: ""
end
