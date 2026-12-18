defmodule CrowdControl.Backend do
  @moduledoc """
  Behaviour for the sandbox that a `CrowdControl.Session` drives.

  A backend owns everything transport-specific about running a CLI: where the
  process lives, how bytes get in and out of it, and how it is torn down.
  `CrowdControl.Session` owns everything else — line splitting, JSON decoding,
  message accumulation, subscriber broadcast, timeouts — and never learns which
  backend it is talking to.

  Four implementations ship:

    * `CrowdControl.Backend.Local` — a local subprocess via `NetRunner`. The
      default, and behaviourally identical to pre-behaviour CrowdControl.
    * `CrowdControl.Backend.Docker` — a container over the Docker Engine API.
    * `CrowdControl.Backend.Kubernetes` — a Pod over the Kubernetes API server,
      session-facing semantics indistinguishable from the Docker one.
    * `CrowdControl.Backend.Sandboxd` — an HTTP agent in a provider-managed sandbox.

  ## Selecting a backend

      CrowdControl.Session.start_link(backend: CrowdControl.Backend.Local)

      CrowdControl.Session.start_link(
        backend: {CrowdControl.Backend.Docker, image: "my-cli:latest"}
      )

  The `{module, config}` form merges `config` into the session opts before
  `c:provision/1` is called. A bare module is equivalent to `{module, []}`.

  ## Two callbacks that are deliberately not what you would guess

  `read/1` is **not** a callback. A blocking synchronous read is the right shape
  for a NIF-backed pipe and the wrong shape for a streamed HTTP body. Instead,
  `c:start_reader/3` inverts the control flow: the backend is handed the session
  pid and becomes responsible for delivering data to it. How it does that is
  opaque — a blocking loop in a linked process, an async HTTP stream, anything.

  `kill/2` is **not** a callback. `:sigterm`/`:sigkill` is POSIX vocabulary that
  a remote sandbox does not have. `c:destroy/1` is the only teardown primitive;
  a backend that *does* have signals (like `Local`) implements its own
  escalation behind it.

  ## The reader contract

  `c:start_reader/3` **must**:

    * deliver output as `GenServer.cast(session_pid, {:stdout_data, binary})`
    * deliver end-of-stream exactly once as `GenServer.cast(session_pid, :eof)`.
      A known terminal failure can instead cast `{:reader_error, reason}`.
      When a recoverable reader loses its connection without evidence of
      completion, cast `{:reader_disconnected, reason}` to leave the sandbox
      and cursor for reattachment rather than treating the loss as EOF.
    * return a pid that is **linked to the calling process**, preserving the
      crash semantics of the original `spawn_link` reader: if the reader dies,
      the session dies with it rather than silently going deaf

  ## The destroy contract

  `c:destroy/1` **must be idempotent**. `Session` calls it from both
  `handle_cast(:eof, _)` and `terminate/2`, and those can both run for a single
  session. It must also tolerate a handle whose underlying resource is already
  gone — a 404 from a remote API is success, not failure.
  Return `:ok` only when teardown succeeded, including any dependent resources.
  Return `{:error, reason}` for an incomplete teardown. For persistent sessions
  the reaper can then retry cleanup without reattaching the CLI.

  ## Error normalization

  Callbacks should return tagged tuples, not raise. Remote backends see failure
  shapes that local ones do not (`%Req.TransportError{}`, `:timeout`, HTTP 5xx),
  and normalizing them is the **backend's** job so that `Session` only ever has
  to reason about one vocabulary. See `safe/2`.
  """

  @typedoc """
  Backend-opaque session handle.

  `Session` never inspects this. For a reattachable backend the scrubbed
  handle must survive `:erlang.term_to_binary/1` and retain the resource's
  identity, including its original inventory. See `c:list_inventory/1`.
  """
  @type handle :: term()

  @typedoc """
  Where a reader should resume from.

  `byte_offset` counts bytes already delivered to the session; `buffer` is the
  partial line left over from the last delivery. A backend consumes only
  `byte_offset` — `Session` re-seeds `buffer` itself before the reader starts.
  Splitting it this way is what makes mid-line resume byte-exact.
  """
  @type cursor :: %{byte_offset: non_neg_integer(), buffer: binary()}

  @doc "Create the sandbox. Called once, before `c:exec/4`."
  @callback provision(opts :: keyword()) :: {:ok, handle()} | {:error, term()}

  @doc """
  Start the CLI inside the sandbox.

  Returns an updated handle so backends can thread exec-specific state (a Docker
  exec id, a tee path) without a second struct.
  """
  @callback exec(handle(), executable :: String.t(), args :: [String.t()], env :: map()) ::
              {:ok, handle()} | {:error, term()}

  @doc """
  Begin delivering output to `session_pid`, resuming from `cursor`.

  See "The reader contract" in the module doc — the linked-pid and cast-shape
  requirements are load-bearing.
  """
  @callback start_reader(handle(), session_pid :: pid(), cursor()) ::
              {:ok, pid()} | {:error, term()}

  @doc """
  Opt in to byte acknowledgements from `CrowdControl.Session`.

  When true, the reader receives `{:cc_ack, byte_size(data)}` after each
  `{:stdout_data, data}` chunk is processed. The reader must consume these
  messages, including while paused. Omit this callback for readers that
  don't use acknowledgements; no messages will accumulate in their mailbox.
  """
  @callback reader_acks?() :: boolean()

  @doc "Write to the CLI's stdin."
  @callback write(handle(), iodata()) :: :ok | {:error, term()}

  @doc "Wait for the CLI to exit. `nil` status means exited-but-unknown."
  @callback await_exit(handle(), timeout()) :: {:ok, integer() | nil} | :timeout

  @doc "Whether the sandbox is still running."
  @callback alive?(handle()) :: boolean()

  @doc "Tear down the sandbox. Must be idempotent — see the module doc."
  @callback destroy(handle()) :: :ok | {:error, term()}

  @doc """
  List sandboxes this backend currently has running.

  Used by `CrowdControl.Reaper` for boot reconciliation, so the result **must**
  be scoped to this node's owner id — a global list would let one node reap
  another's sandboxes. Backends that cannot outlive their session return
  `{:ok, []}`.

  Return a complete inventory or an error, never a partial success. Each
  recoverable live handle must expose the binary `:session_key` supplied to
  `c:provision/1` and identify the same sandbox for its entire lifetime.
  Do not reuse keys. If the handle has an `:owner` field, it must contain
  the exact owner, not a hash, a sanitized label, or `nil`. The reaper uses
  the live handle with the stored cursor; include any resource-specific
  paths needed to resume the original stream.
  """
  @callback list_live(opts :: keyword()) :: {:ok, [handle()]} | {:error, term()}

  @type inventory_matcher :: (handle() -> {:ok, handle()} | :skip | :live_only)

  @doc """
  List live handles and return a matcher bound to the **same** inventory.

  The matcher accepts a persisted handle. Return `{:ok, handle}` only if this
  listing covers its original target; the returned handle must address that
  target for teardown. It may use current credentials but must preserve the
  session key, owner and resource identity. It is never persisted.
  Return `:skip` for a different inventory, or `:live_only` to allow recovery
  on an unambiguous owned live key without allowing stale pruning.

  Resolve mutable connection defaults once, before listing. Persist stable,
  non-secret target identity at provision time, rather than inferring a legacy
  handle's original target from today's defaults. Backends without this
  callback use `c:list_live/1` with `:live_only` matching.
  """
  @callback list_inventory(keyword()) :: {:ok, [handle()], inventory_matcher()} | {:error, term()}

  @doc """
  Whether a session can persist its handle and cursor for `c:reattach/2`.

  Defaults to `false`: sessions do not write checkpoints. A backend that
  returns `true` must also support discovery of its surviving sandboxes.
  """
  @callback reattachable?() :: boolean()

  @doc """
  Age of a live sandbox in milliseconds, or `nil` if unknown.

  The reaper spares unstored sandboxes younger than `:reap_grace_ms` and
  those whose age is unknown. Omitting this callback opts out of the age
  check entirely. Implement it if provisioning can expose a sandbox before
  its first checkpoint.
  """
  @callback age_ms(handle()) :: non_neg_integer() | nil

  @doc """
  Remove orphaned objects not covered by `c:list_live/1` and count them.

  Optional; by default there is no additional sweep. The reaper calls this
  only after a successful listing for these options. The backend must verify
  ownership, absence of a live sandbox and a safe age before deleting objects.
  """
  @callback sweep_orphans(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}

  @doc """
  Re-establish control of a sandbox that outlived its session.

  Backends without durable sandboxes return `{:error, :not_supported}`.
  """
  @callback reattach(handle(), cursor()) :: {:ok, handle()} | {:error, term()}

  @doc "Copy a local workspace into the sandbox. Optional; no backend ships this yet."
  @callback push_workspace(handle(), Path.t()) :: :ok | {:error, term()}

  @doc "Copy artifacts out of the sandbox. Optional; no backend ships this yet."
  @callback pull_artifacts(handle(), Path.t()) :: :ok | {:error, term()}

  @doc """
  Return a copy of `handle` with credentials removed, for persistence.

  A handle often carries the backend config it was built from, and that config
  can contain an API key. `CrowdControl.Store` records outlive the VM — on disk,
  with `Store.DETS` — so a handle must be safe to write down. Nothing about
  reattaching needs a credential: the sandbox already has its environment.

  Optional; backends whose handles hold nothing sensitive can omit it.
  """
  @callback scrub(handle()) :: handle()

  @optional_callbacks push_workspace: 2,
                      pull_artifacts: 2,
                      scrub: 1,
                      list_inventory: 1,
                      reattachable?: 0,
                      age_ms: 1,
                      sweep_orphans: 1,
                      reader_acks?: 0

  @doc false
  def reader_acks?(module) do
    function_exported?(module, :reader_acks?, 0) and module.reader_acks?()
  end

  @doc false
  def list_inventory(module, opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :list_inventory, 1) do
      module.list_inventory(opts)
    else
      with {:ok, live} <- module.list_live(opts), do: {:ok, live, &live_only/1}
    end
  end

  defp live_only(_handle), do: :live_only

  @doc """
  Scrub `handle` via the backend's `c:scrub/1`, if it defines one.

  Returns the handle untouched for backends that do not.
  """
  @spec scrub(module(), handle()) :: handle()
  def scrub(module, handle) do
    if Code.ensure_loaded?(module) and function_exported?(module, :scrub, 1) do
      module.scrub(handle)
    else
      handle
    end
  end

  @doc """
  Resolve the `:backend` option into `{module, opts}`.

  Accepts a bare module or a `{module, config}` tuple, and merges any config
  into `opts`. Defaults to `CrowdControl.Backend.Local`.

      iex> CrowdControl.Backend.resolve([])
      {CrowdControl.Backend.Local, []}

      iex> CrowdControl.Backend.resolve(backend: {CrowdControl.Backend.Local, image: "x"})
      {CrowdControl.Backend.Local, [image: "x"]}
  """
  @spec resolve(keyword()) :: {module(), keyword()}
  def resolve(opts) do
    rest = Keyword.delete(opts, :backend)

    case Keyword.get(opts, :backend, CrowdControl.Backend.Local) do
      {module, config} when is_atom(module) and is_list(config) ->
        {module, Keyword.merge(rest, config)}

      module when is_atom(module) and not is_nil(module) ->
        {module, rest}

      other ->
        raise ArgumentError,
              ":backend must be a module or {module, keyword}, got: #{inspect(other)}"
    end
  end

  @doc """
  A cursor pointing at the start of the stream.

      iex> CrowdControl.Backend.new_cursor()
      %{byte_offset: 0, buffer: ""}
  """
  @spec new_cursor() :: cursor()
  def new_cursor, do: %{byte_offset: 0, buffer: ""}

  @doc """
  Whether `module` can reattach to a sandbox that outlived its session.

  `Session` uses this to decide whether persisting to `CrowdControl.Store` is
  worth the per-chunk write. A backend whose sandbox dies with the session has
  nothing to reattach to, so the write would be pure overhead.
  """
  @spec reattachable?(module()) :: boolean()
  def reattachable?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :reattachable?, 0) and
      module.reattachable?()
  end

  @doc """
  Run `fun`, returning `default` if it exits.

  Every teardown-path call into a backend goes through this. The discipline it
  encodes is narrow on purpose:

    * `NetRunner.Process.{await_exit,alive?,kill}` are `GenServer.call`s, so a
      dead or stale daemon raises an `:exit`, never an `:error`. Catching that
      is the difference between a tidy shutdown and a crashed session.
    * It catches **only** `:exit`. A `rescue` here would swallow genuine bugs —
      `UndefinedFunctionError`, `FunctionClauseError`, a typo in a backend —
      and turn them into silent "sandbox unavailable". Those must surface.

  Remote backends have failure shapes that are not exits at all
  (`{:error, %Req.TransportError{}}`, an HTTP 500, a `:timeout`). Normalize
  those **inside the backend**, before they reach `Session`, so that `Session`
  keeps having exactly one failure vocabulary to handle.
  """
  @spec safe((-> result), default) :: result | default when result: term(), default: term()
  def safe(fun, default) when is_function(fun, 0) do
    fun.()
  catch
    :exit, _ -> default
  end
end
