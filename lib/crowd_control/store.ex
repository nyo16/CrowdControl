defmodule CrowdControl.Store do
  @moduledoc """
  Behaviour for persisting enough session state to reattach after a restart.

  A remote sandbox outlives the `CrowdControl.Session` that created it. When the
  VM restarts, the only way to find those sandboxes again — and to resume
  reading their output without losing or duplicating a byte — is a record
  written before the crash. That is what a store holds.

  Two implementations ship, neither adding a dependency:

    * `CrowdControl.Store.ETS` — in-memory, the default. Survives a session
      crash but not a node restart.
    * `CrowdControl.Store.DETS` — disk-backed, survives a node restart.

  Callers wanting cross-node durability implement this behaviour over Ecto,
  Redis, or anything else; it is four functions.

  ## Configuration

      config :crowd_control, :store, CrowdControl.Store.ETS

      config :crowd_control, :store, {CrowdControl.Store.DETS, path: "/var/lib/cc/sessions.dets"}

  ## What is stored, and what deliberately is not

  See `t:t/0`. The cursor halves — `:byte_offset` and `:buffer` — are the
  point of the whole thing: `byte_offset` says where to resume reading the
  sandbox's output file, and `:buffer` carries the partial line that was
  in-flight when the session died. Reattaching seeds the buffer and reads from
  the offset, so a line split across the failure is rejoined exactly.

  **Not** stored:

    * `messages` / `message_count` — already a lossy window capped by
      `:max_messages`, and rebuildable by replaying the sandbox's output from
      offset 0 if a caller ever needs it
    * `subscribers` — pids, meaningless after a restart; callers re-`subscribe/1`
    * `timeout_ref`, `reader` — process-local, rebuilt on reattach

  ## Only reattachable backends write

  `CrowdControl.Backend.Local` cannot reattach — a local subprocess dies with
  the VM — so a store write per stdout chunk would be pure overhead. `Session`
  checks `CrowdControl.Backend.reattachable?/1` and skips persistence entirely
  for such backends.

  ## Two different ids

  Records are keyed by the **CrowdControl session key** — a random id minted by
  `CrowdControl.Session` at startup, before the sandbox is provisioned, and
  stamped onto the sandbox as the `crowd_control.session` label. That label is
  what lets `CrowdControl.Reaper` match a running container back to its record.

  The CLI's *own* session id (`:session_id`) is a different thing: it does not
  exist until the CLI emits `system/init`, and it is only useful for `--resume`.
  Keying on it would leave every session unfindable for the first few hundred
  milliseconds of its life — precisely the window in which a crash strands a
  container nobody can reap.
  """

  alias CrowdControl.{Backend, Provider}

  @typedoc """
  A persisted session.

    * `:key` — the CrowdControl session key; the store key and sandbox label
    * `:session_id` — the **CLI's** own session id, used for `--resume`. `nil`
      until the CLI emits `system/init`.
    * `:backend` — the backend module, so the reaper knows who owns the handle
    * `:handle` — backend-opaque; must survive `:erlang.term_to_binary/1`
    * `:byte_offset` — bytes of sandbox output already delivered to the session
    * `:buffer` — partial line in flight at the last write
    * `:opts` — the session opts, replayed on reattach
    * `:owner` — this node's owner id; scopes reaping (see `CrowdControl.Reaper`)
    * `:updated_at` — `System.system_time(:millisecond)`
    * `:cleanup_pending` — when true, retry destruction only; never reattach.
      Absent from active sessions and legacy records.
    * `:control` — see `t:control/0`; absent from records written before it
      existed, which reattach as if nothing were pending
  """
  @type t :: %{
          required(:key) => String.t(),
          required(:session_id) => String.t() | nil,
          required(:backend) => module(),
          required(:handle) => term(),
          required(:byte_offset) => non_neg_integer(),
          required(:buffer) => binary(),
          required(:opts) => keyword(),
          required(:owner) => String.t(),
          required(:updated_at) => integer(),
          optional(:cleanup_pending) => boolean(),
          optional(:control) => control() | nil,
          optional(atom()) => term()
        }

  @typedoc "Checkpointed session spend in USD, current turn and that turn's highest reported cost."
  @type cost :: %{total: number(), turn: non_neg_integer(), peak: number()}

  @typedoc """
  The control-protocol state a reattached session resumes from.

    * `:pending` — CLI control requests received but not yet answered, keyed
      `{request_id, byte_offset}`, each `%{subtype, request, status}`
    * `:turn_deadline_at` — when the turn deadline fires, wall-clock ms; `nil`
      while paused or disarmed
    * `:paused_remaining_ms` — what was left of the deadline when a pending
      permission request paused it
    * `:gate` — what the SDK tool gate has learnt (permission mode, granted
      tools, one-shot approvals)
    * `:cost` — running session spend and the per-turn high-water mark
    * `:turns` — `%{prompt_seq, attributed}`: prompts written, and the newest
      one a result was attributed to. Absent from older records, which
      reattach at turn 0
  """
  @type control :: %{
          required(:pending) => %{optional({String.t(), non_neg_integer() | nil}) => map()},
          required(:turn_deadline_at) => integer() | nil,
          required(:paused_remaining_ms) => non_neg_integer() | nil,
          optional(:gate) => map(),
          optional(:cost) => cost() | nil,
          optional(:turns) => %{prompt_seq: non_neg_integer(), attributed: non_neg_integer()}
        }

  @doc "Insert or replace an already scrubbed record for `key`."
  @callback put(key :: String.t(), t()) :: :ok

  @doc "Fetch a record, or `:error` if absent."
  @callback get(key :: String.t()) :: {:ok, t()} | :error

  @doc "Remove a record. Absent is success."
  @callback delete(key :: String.t()) :: :ok

  @doc "Every record currently held."
  @callback all() :: [t()]

  @default_store CrowdControl.Store.ETS

  @doc """
  The configured store as `{module, opts}`.

  Accepts a bare module or a `{module, opts}` tuple, mirroring
  `CrowdControl.Backend.resolve/1`.
  """
  @spec resolve() :: {module(), keyword()}
  def resolve do
    case Application.get_env(:crowd_control, :store, @default_store) do
      {module, opts} when is_atom(module) and is_list(opts) ->
        {module, opts}

      module when is_atom(module) and not is_nil(module) ->
        {module, []}

      other ->
        raise ArgumentError,
              "config :crowd_control, :store must be a module or {module, keyword}, " <>
                "got: #{inspect(other)}"
    end
  end

  @doc "The configured store module."
  @spec impl() :: module()
  def impl, do: resolve() |> elem(0)

  @doc """
  This node's owner id.

  Every sandbox is labelled with it, and `CrowdControl.Reaper` only ever
  destroys sandboxes carrying its own. Two nodes with independent stores
  therefore cannot reap each other's work. Defaults to `to_string(node())`.

      config :crowd_control, :owner_id, "prod-worker-1"
  """
  @spec owner_id() :: String.t()
  def owner_id do
    case Application.get_env(:crowd_control, :owner_id) do
      nil -> to_string(node())
      id when is_binary(id) -> id
      other -> raise ArgumentError, ":owner_id must be a binary, got: #{inspect(other)}"
    end
  end

  @doc """
  Build a record from session state.

  Stamps `:owner` and `:updated_at` so callers cannot forget them.
  """
  @spec build(keyword()) :: t()
  def build(fields) do
    %{
      key: Keyword.fetch!(fields, :key),
      session_id: Keyword.get(fields, :session_id),
      backend: Keyword.fetch!(fields, :backend),
      handle: Keyword.fetch!(fields, :handle),
      byte_offset: Keyword.get(fields, :byte_offset, 0),
      buffer: Keyword.get(fields, :buffer, ""),
      opts: Keyword.get(fields, :opts, []),
      owner: Keyword.get(fields, :owner) || owner_id(),
      updated_at: Keyword.get(fields, :updated_at) || System.system_time(:millisecond),
      control: Keyword.get(fields, :control)
    }
  end

  # --- Convenience dispatch to the configured store ---

  @doc "Write an already scrubbed record via the configured store. This is a low-level storage API."
  @spec put(String.t(), t()) :: :ok
  def put(key, record), do: impl().put(key, record)

  @doc "Read via the configured store, stripping launch credentials even from older records."
  @spec get(String.t()) :: {:ok, t()} | :error
  def get(key) do
    case impl().get(key) do
      {:ok, record} -> {:ok, scrub_record(record)}
      :error -> :error
    end
  end

  @doc "Delete via the configured store."
  @spec delete(String.t()) :: :ok
  def delete(key), do: impl().delete(key)

  @doc """
  Credential-bearing option keys, stripped before anything is persisted.

  `:sandboxd_secret` is here even though it is normally read from application
  config rather than passed in opts: a caller *may* pass it, and a stray copy in
  a persisted record would defeat the entire point of deriving the agent token
  instead of storing it.

  `:gce_config` holds a `%GcpCompute.Config{}`, which carries a live
  token-provider argument. It is not a secret by name, which is exactly why it
  needs naming here.
  """
  @spec secret_keys() :: [atom()]
  def secret_keys do
    [
      :api_key,
      :session_token,
      :oauth_token,
      :custom_provider,
      :env,
      :proxy_token,
      :auth_token,
      :sandboxd_secret,
      :gce_config,
      :token_provider,
      :kubeconfig,
      :req_options,
      :req_adapter,
      :agent_env,
      :resolved_docker_host,
      :docker_host,
      :api_url,
      :proxy_url,
      :base_url,
      :sandboxd_url,
      :mcp_config,
      :settings,
      :settings_json,
      :agents,
      :extra_args,
      :prompt,
      :system_prompt,
      :append_system_prompt
    ]
  end

  # Reattachment never launches the CLI or provisions another sandbox. Only
  # the running protocol, limits and control callbacks need session options.
  @session_keys [
    :agent,
    :backend,
    :provider,
    :timeout,
    :idle_timeout,
    :max_prompt_size,
    :max_line_bytes,
    :max_stream_bytes,
    :max_messages,
    :can_use_tool,
    :hooks,
    :sdk_mcp_servers,
    :on_control_request,
    :permission_timeout,
    :interrupt_grace,
    :max_pending_control,
    :reattach_reply_timeout,
    :allowed_tools,
    :permission_mode,
    :streaming_behavior
  ]
  @backends [Backend.Docker, Backend.Kubernetes, Backend.Sandboxd]
  @providers [Provider.Docker, Provider.Compose, Provider.Gce]

  @doc """
  Keep recovery options, including inside backend and provider tuples.

  Built-in sessions retain only the agent, control protocol and runtime
  bounds. The handle, not the session options, identifies the target.
  Custom adapters can need additional data to resume. Their options retain
  unknown keys, but lose `secret_keys/0` and service environments and files.
  Do not put secrets in custom options or callback arguments.

      iex> CrowdControl.Store.scrub_opts(api_key: "sk-real", timeout: 5000)
      [timeout: 5000]

      iex> CrowdControl.Store.scrub_opts(
      ...>   backend: {MyBackend, session_token: "ccst_x", provider: {MyProvider, api_key: "p", region: "eu"}},
      ...>   timeout: 5000
      ...> )
      [backend: {MyBackend, provider: {MyProvider, region: "eu"}}, timeout: 5000]
  """
  @spec scrub_opts(keyword()) :: keyword()
  def scrub_opts(opts) when is_list(opts), do: scrub_opts(opts, nil)
  def scrub_opts(other), do: other

  defp scrub_opts(opts, fallback) do
    {backend, config} = adapter(opts[:backend] || fallback)
    {provider, _} = adapter(config[:provider] || opts[:provider])
    agent = opts[:agent] || config[:agent]

    custom_agent? =
      agent not in [
        nil,
        :claude,
        :claude_code,
        :open_code,
        :opencode,
        :omp,
        CrowdControl.Agent.ClaudeCode,
        CrowdControl.Agent.Omp
      ]

    custom_provider? = backend == Backend.Sandboxd and provider not in [nil | @providers]
    plugin? = custom_agent? or custom_provider?

    opts
    |> pin_agent(backend, agent)
    |> scrub_level(backend in @backends and not plugin?, plugin?)
  end

  # Older sessions could rely on the executable name for agent inference.
  defp pin_agent(opts, backend, agent) do
    cond do
      backend not in @backends or opts[:agent] != nil -> opts
      agent != nil -> Keyword.put(opts, :agent, agent)
      opts[:executable] -> Keyword.put(opts, :agent, CrowdControl.Agent.resolve(opts))
      true -> opts
    end
  end

  defp adapter({module, config}) when is_list(config), do: {module, config}
  defp adapter(module), do: {module, []}

  defp scrub_level(opts, builtin?, plugin?) do
    kept =
      if builtin? do
        # omp also calls its launch-only hook paths :hooks. Only a callback
        # map is part of the running control protocol.
        for {key, value} <- opts,
            key in @session_keys,
            key != :hooks or is_map(value),
            key != :provider or not is_binary(value),
            do: {key, value}
      else
        Keyword.drop(opts, secret_keys())
      end

    Enum.map(kept, fn
      {:backend, {module, config}} when is_atom(module) and is_list(config) ->
        {:backend, {module, scrub_level(config, module in @backends and not plugin?, plugin?)}}

      {:provider, {module, config}} when module in @providers and is_list(config) ->
        {:provider, {module, Keyword.take(config, [:project, :zone])}}

      {:provider, {module, config}} when is_atom(module) and is_list(config) ->
        {:provider, {module, scrub_level(config, false, true)}}

      {:services, specs} when is_list(specs) ->
        {:services, scrub_services(specs)}

      entry ->
        entry
    end)
  end

  @doc """
  Strip `:env` and `:files` from each service spec in a `:services` list.

  A service's `:env` is where a proxy's upstream key, a database password or a
  browser capability token lives. `:files` is configuration rather than
  credentials by contract, but it is up to 1 MiB per service that nothing after
  provisioning reads. Neither is needed to reattach or tear down. Anything that
  is not a map is kept unchanged; a `%CrowdControl.Service{}` keeps its shape,
  with both fields emptied.

      iex> CrowdControl.Store.scrub_services([%{name: "db", env: %{"PASSWORD" => "s"}, image: "pg:16"}])
      [%{name: "db", image: "pg:16"}]
  """
  @spec scrub_services(list()) :: list()
  def scrub_services(specs) when is_list(specs), do: Enum.map(specs, &scrub_service/1)

  defp scrub_service(%CrowdControl.Service{} = service), do: %{service | env: %{}, files: []}
  defp scrub_service(spec) when is_map(spec), do: Map.drop(spec, [:env, :files, "env", "files"])
  defp scrub_service(spec), do: spec

  @doc """
  Remove launch credentials from a persisted record, preserving its cursor and
  metadata. Useful for migrating a custom store while its writers are stopped.

  Built-in handles contain known option lists. Third-party handles are opaque:
  their live `scrub/1` callback is not a migration for already persisted data.
  """
  @spec scrub_record(t()) :: t()
  def scrub_record(record) do
    %{
      record
      | opts: scrub_opts(record.opts, record.backend),
        handle: scrub_stored_handle(record.handle)
    }
  end

  defp scrub_stored_handle(%{__struct__: Backend.Sandboxd} = handle) do
    %{
      handle
      | endpoint: nil,
        config: Keyword.take(handle.config, [:max_inflight_bytes]),
        provider_handle: scrub_stored_handle(handle.provider_handle)
    }
  end

  defp scrub_stored_handle(%{__struct__: module} = handle)
       when module in [Backend.Kubernetes, Backend.Docker, Provider.Compose, Provider.Docker],
       do: module.scrub(handle)

  # Migration must also work on a node without the optional provider installed.
  defp scrub_stored_handle(%{__struct__: Provider.Gce} = handle) do
    endpoint = Map.get(handle, :api_endpoint_id) || legacy_endpoint_id(handle.config)

    handle
    |> Map.put(:api_endpoint_id, endpoint)
    |> Map.put(:config, [])
    |> Map.put(:tunnel, nil)
  end

  defp scrub_stored_handle(handle), do: handle

  defp legacy_endpoint_id(config) do
    url =
      case config[:gce_config] do
        %{base_url: url} -> url
        _ -> config[:base_url]
      end

    if is_binary(url), do: :crypto.hash(:sha256, url)
  end

  @doc """
  Mint a new session key.

  Hex so it is safe as a container label value and a filename component.
  """
  @spec new_key() :: String.t()
  def new_key, do: 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc "List via the configured store with the same legacy credential scrub as `get/1`."
  @spec all() :: [t()]
  def all, do: Enum.map(impl().all(), &scrub_record/1)
end
