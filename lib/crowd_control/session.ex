defmodule CrowdControl.Session do
  @moduledoc """
  GenServer managing a single coding-agent CLI instance.

  Each session drives a `CrowdControl.Backend` — a local subprocess by default,
  or a container — plus a linked reader process that delivers stdout. The
  session buffers partial lines, decodes JSON messages, and broadcasts them to
  subscribers. Everything from line splitting onward is transport-agnostic: the
  session never learns which backend it is talking to.

  Subscribers receive messages of the form `{:crowd_control, session_pid, payload}`
  where `payload` is one of `t:CrowdControl.Protocol.message/0`,
  `{:exit, exit_status}`, `{:timeout, :session_expired}` (the turn deadline),
  `{:timeout, :idle_expired}` (the `:idle_timeout`), or `{:error, reason}`
  (e.g. `{:error, :line_too_large}` when a single newline-free output line
  exceeds `:max_line_bytes`, or `{:error, {:write_failed, reason}}` when a
  prompt or control answer could not be written to the CLI).

  Every `{:result, subtype, map}` carries the turn it answers under `"turn"`:
  the number of the prompt, counting from 1. Claude Code echoes each prompt's
  uuid (see `CrowdControl.Protocol.prompt_uuid/2`) on its result, so a result
  that arrives after a later prompt was written is still stamped with its own
  turn; a result that answers several queued prompts at once also lists them,
  ascending, under `"turns"`. Without an echo (omp, an interrupted turn) the
  result is stamped with the newest prompt written and has no `"turns"`.

  `"total_cost_usd"` retains the adapter's original meaning. Once an adapter
  reports a price, `"session_cost_usd"` carries the running session spend in
  USD, including for agents like omp that report one turn at a time.

  Control frames are the session's business, not the subscribers': answers to
  the session's own requests, `keep_alive` heartbeats and incoming control
  requests are not broadcast. Subscribers see a control request only when its
  callback defers it (see "Control protocol" below).

  ## Options

  Session-lifecycle options (CLI/argv options are forwarded to the agent
  adapter's `build_command/1`, e.g. `CrowdControl.CLI.build_command/1`):

    * `:agent` - `CrowdControl.Agent` adapter selecting the CLI dialect:
      `:claude` (default), `:omp`, or an adapter module. Inferred from
      `:executable` when omitted.
    * `:backend` - `CrowdControl.Backend` implementation, either a module or a
      `{module, config}` tuple. Nested agent and control options override
      outer ones. The outer `:timeout` is only the session deadline; set
      backend and provider timeouts inside their respective tuples. Defaults
      to `CrowdControl.Backend.Local`. What a reattachable backend persists is
      scrubbed by `CrowdControl.Store.scrub_opts/1`: credentials, service `:env`
      and `:files` are dropped at every level, including inside this tuple.
    * `:prompt` - initial prompt sent once the CLI starts (optional). Validated
      like `send_prompt/2` before provisioning. A failed initial write stops
      startup with `{:error, {:write_failed, reason}}`.
    * `:timeout` - ceiling in ms on a single **turn**, after which the session
      self-expires and broadcasts `{:timeout, :session_expired}`. The timer is
      armed at start and re-armed by `send_prompt/2` — **not** by output, so a
      turn that streams for longer than this is still killed mid-flight. Size it
      against the slowest turn you expect, not the length of the conversation;
      long autonomous tasks against a self-hosted model routinely need more than
      the default. Use `:infinity` or `nil` to disable. Defaults to `300_000`.
      The timer is paused while a permission request (or a deferred hook) is
      waiting on an answer, and a reattached session keeps the deadline it had.
    * `:idle_timeout` - ms a turn in flight may produce no output at all before
      the session gives up on it, as the turn deadline does: `interrupt` first
      (within `:interrupt_grace`), then destroy, broadcasting
      `{:timeout, :idle_expired}`. Any output resets it, `keep_alive`
      heartbeats included, so it catches a hung CLI, not a slow model. Armed
      only while a prompt awaits its result, stopped while a permission request
      is pending (and restarted in full once it is answered), and restarted in
      full after a reattach. Off (`nil`) by default; a long silent tool call
      (a build, a test suite) needs a value above its runtime. Which prompts
      await a result is known from the CLI's uuid echo: a result without one
      (omp, an interrupted Claude turn) counts as answering every prompt
      written so far, so a prompt queued behind it is not watched -- the safe
      side, since assuming otherwise would expire sessions that are merely
      idle. Output from inside the sandbox also restarts it, so it detects a
      hung CLI, not a hostile one; `:timeout` bounds that.
    * `:max_prompt_size` - reject prompts whose byte size exceeds this with
      `{:error, :prompt_too_large}` (optional; unbounded when unset)
    * `:max_line_bytes` - cap for a single newline-free output line. Exceeding it
      kills the subprocess and broadcasts `{:error, :line_too_large}` rather than
      buffering an unbounded remainder. Defaults to `1_048_576` (1 MiB).
    * `:max_stream_bytes` - cap on a session's **total** output. Exceeding it
      destroys the sandbox and broadcasts `{:error, :stream_too_large}`. Mainly
      for remote backends, whose output file grows without bound; unbounded when
      unset.
    * `:max_messages` - cap on messages retained for `get_messages/1`; oldest are
      dropped past the cap. Live subscribers are unaffected. Clamped to `>= 0`.
      Defaults to `10_000`.

  ## Control protocol

  An agent with the `:control` capability (`CrowdControl.Agent.ClaudeCode`)
  speaks the stream-json control protocol. These options switch it on; each
  callback is an MFA tuple `{module, function, extra_args}`, called as
  `apply(module, function, [request, context | extra_args])`. Funs are refused
  at start with `ArgumentError`, because session options are persisted and a
  closure cannot be; so are funs, pids, references and ports anywhere inside
  `extra_args`. `extra_args` are persisted to `CrowdControl.Store` as given, so
  they **must not hold secrets**: look a credential up inside the callback. The
  options may be given at top level or inside a `backend: {module, config}`
  tuple; either way a reattached session keeps them.

  Control requests arrive on the CLI's output, a stream the sandbox can write
  to (on a remote backend, the capture file), so any of them may be forged.
  Hooks, `:on_control_request` and SDK tools therefore receive
  sandbox-controllable input and must authorize their own arguments. The
  output capture is only partly trusted while model code runs under the CLI's
  uid: a captured line is the sandbox's word, not the CLI's. See `SECURITY.md`.

    * `:can_use_tool` - answers the CLI's tool-permission requests. `request` is
      the `can_use_tool` request map (`"tool_name"`, `"input"`,
      `"tool_use_id"`, ...). Returns `{:allow, input}`, `{:allow, input,
      permission_updates}`, `{:deny, message}`, `{:deny, message, interrupt:
      true}` or `:defer`. The input is always sent back as `updatedInput`, so
      pass the original to allow it unchanged.
    * `:hooks` - hook callbacks, see `CrowdControl.Agent.ClaudeCode`. Each
      returns `{:ok, hook_output}`, `{:error, message}` or `:defer`. Hooks are
      not gated: there is no approval to pair them with, so treat their input
      as untrusted.
    * `:sdk_mcp_servers` - a map of name to `CrowdControl.SdkMcp.tool_server/2`
      spec, answered in-BEAM. With `:can_use_tool` configured, a `tools/call`
      runs only if the tool is pre-approved (it matches an `:allowed_tools`
      entry -- `"mcp__<server>__<tool>"`, `"mcp__<server>"` or
      `"mcp__<server>__*"` --, the permission mode is `"bypassPermissions"`
      (from `:permission_mode`, a `setMode` update in an allow's permission
      updates, or a `set_permission_mode/2` the CLI acknowledged), or a
      `{:allow, input, updates}` granted it an `addRules` allow rule this
      session), or if a `can_use_tool` allow for `"mcp__<server>__<tool>"` was
      answered earlier in the turn with exactly the call's arguments as its
      input; each such allow covers one call, and unused ones are cleared at
      the turn's result. Any other call is refused with the JSON-RPC error
      `-32001` `"tool call not approved"` and a decision event with
      `source: :gate`. The gate's state is persisted, so a reattached session
      keeps what it learnt. Without `:can_use_tool` nothing is gated.
    * `:on_control_request` - any other CLI request subtype; returns
      `{:ok, response}`, `{:error, message}` or `:defer`. Without it such a
      request is answered with an error, so the CLI never waits.
    * `:permission_timeout` - ms a permission request may stay unanswered before
      it is denied with `"permission timed out"`. Defaults to `:infinity`.
    * `:interrupt_grace` - when the turn deadline passes, an `:interrupt`-capable
      agent is first sent `interrupt`, and the sandbox is destroyed only if no
      result arrives within this many ms. Defaults to `30_000` for sessions using
      a control feature and to `0` (destroy at the deadline) otherwise.
    * `:max_pending_control` - how many CLI control requests may wait on an
      answer at once. Past it a new request is answered at once with an error
      (a deny for a permission request, with a decision event
      `source: :cap`; a JSON-RPC error for an MCP message; an error response
      for the rest) and is not persisted, so a flood of forged requests bounds
      memory and Store writes. The first refusal in a turn is logged.
      Defaults to `64`.
    * `:reattach_reply_timeout` - test-only. ms a reattached session waits for
      its `initialize` reply before it falls back to the permission requests it
      persisted. Defaults to `60_000`.

  `context` is `%{session: pid, store_key: key, request_id: id, subtype: subtype}`.
  Callbacks run under `CrowdControl.CallbackSupervisor`, so one that blocks on a
  human never stalls the session, and a callback still running when its session
  dies, however it dies, is killed with it. A callback that crashes, or returns
  anything else -- including a decision that cannot be encoded as JSON -- is
  answered as a failure (a deny for a permission request).

  A callback that returns `:defer` leaves the request pending; subscribers get
  `{:control_request, request_id, subtype, request}` (again on every later
  `subscribe/1`) and answer it with `respond/3`. When the CLI withdraws a
  request it is dropped and subscribers get `{:control_cancelled, request_id}`.

  A request the session has persisted but not answered survives a host restart:
  on reattach the session re-sends `initialize`, takes the CLI's
  `pending_permission_requests` as the truth for permission requests, and runs
  the rest again. Callbacks are therefore **at-least-once**; make them
  idempotent by `request_id`. An MCP tool call is re-run only if the tool is
  declared `idempotent: true`; otherwise the CLI gets a JSON-RPC error.

  A session using a control feature refuses a Claude Code older than
  `CrowdControl.CLI.min_version/0`: `CrowdControl.Backend.Local` checks
  `--version` before spawning (start fails with `{:cli_version, have, need}`),
  and every backend checks the `system/init` frame, broadcasting
  `{:error, {:cli_version, have, need}}` and stopping. A version that cannot be
  read (no Claude Code `--version` banner, or an unparsable one) passes the
  gate with a logged warning (D8): refusing would lock out a CLI whose banner
  merely changed shape.
  """

  # A fresh start provisions a sandbox and may submit a paid prompt. Never
  # replay it, or restart a recovery child with its old cursor. The reaper
  # starts a new attachment from the store if the sandbox survived.
  use GenServer, restart: :temporary

  require Logger

  alias CrowdControl.{Agent, Backend, Cleanup, Protocol, Store}

  alias CrowdControl.Session.{
    Callbacks,
    Collectors,
    Control,
    Deadlines,
    History,
    Instrumentation,
    Lifecycle,
    Options,
    Outbound,
    Output,
    Recovery,
    Turns
  }

  @default_timeout 300_000
  # 1 MiB, matching the `maxFrameBytes` omp advertises in its ready frame. A
  # lower cap would destroy a session over a frame omp considers legal, which
  # is a worse failure than the 48 KiB of extra headroom this costs.
  @default_max_line_bytes 1_048_576
  @default_max_messages 10_000

  # The host-side wait for a control request's answer; the CLI has none.
  @control_timeout 60_000

  defstruct [
    :agent,
    :backend,
    :backend_state,
    :reader,
    :session_id,
    :store_key,
    :owner,
    :opts,
    # The same adapter view is used for command building and framing.
    :agent_opts,
    :timeout,
    :timeout_ref,
    :max_prompt_size,
    :exit_status,
    :max_line_bytes,
    :max_stream_bytes,
    :max_messages,
    # Monotonic start, for the session stop event's duration.
    :started_at,
    # Set by a line that ends the session (a too-old CLI); Output stops consuming lines.
    :fatal,
    :cost,
    status: :starting,
    # nil while the CLI can accept another turn, then the outcome of teardown.
    cleanup_result: nil,
    persist?: false,
    subscribers: %{},
    collectors: %{},
    buffer: "",
    byte_offset: 0,
    # One current-turn result survives eviction for a late collector, even
    # when history is disabled. It is not part of public subscriber replay.
    history: %{messages: :queue.new(), count: 0, evicted_result: nil},
    prompt_seq: 0,
    # The highest turn a result has been attributed to; prompts above it are
    # still waiting for theirs. Persisted with `prompt_seq` (see Recovery.persist/1).
    attributed_seq: 0,
    # `{monotonic start of the turn in flight, prompts queued behind it}`, or
    # nil between turns: a queued prompt's turn starts when the one before it
    # ends. O(1) however many prompts never see a result.
    turn_span: nil,
    control: %Control{}
  ]

  @type t :: %__MODULE__{}
  @type session :: pid()
  @type status :: :starting | :running | :completed | :error

  @typedoc """
  An answer for `respond/3`: a `t:CrowdControl.Protocol.permission_decision/0`
  for `can_use_tool`, `{:ok, map} | {:error, message}` for any other subtype.
  """
  @type decision :: Protocol.permission_decision() | Protocol.control_result()

  @typedoc "A pending CLI request, as listed by `pending_requests/1`."
  @type pending_request :: %{
          request_id: Protocol.request_id(),
          subtype: String.t(),
          request: map(),
          status: :received | :dispatched | :deferred
        }

  # --- Public API ---

  @doc "Start a session linked to the caller."
  @spec start_link(
          keyword()
          | {:recover, String.t(), Backend.handle()}
          | {:launch, pid(), reference(), keyword()}
        ) :: GenServer.on_start()
  def start_link({:recover, key, handle}), do: start_attachment(key, handle, nil)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  # The `:timeout` a session runs with when given none; `CrowdControl.run/2`
  # sizes its backstop from it.
  @doc false
  @spec default_timeout() :: pos_integer()
  def default_timeout, do: @default_timeout

  @doc """
  Send a user prompt to the CLI subprocess.

  Returns `:ok` on success or `{:error, reason}` where reason is one of
  `:invalid_prompt`, `:prompt_too_large`, `:completed`, `:error`. A write that
  fails after validation is broadcast as `{:error, {:write_failed, reason}}`.
  """
  @spec send_prompt(session(), binary()) :: :ok | {:error, atom()}
  def send_prompt(session, prompt) do
    GenServer.call(session, {:send_prompt, prompt})
  end

  @doc "Get the current session status."
  @spec get_status(session()) :: status()
  def get_status(session) do
    GenServer.call(session, :get_status)
  end

  @doc "Get the session ID (assigned by the CLI on init)."
  @spec get_session_id(session()) :: String.t() | nil
  def get_session_id(session) do
    GenServer.call(session, :get_session_id)
  end

  @doc """
  The turn currently in flight, i.e. the number of prompts written so far.

  Every `{:result, _, map}` carries the same number under `"turn"`. A collector
  that reads this *before* subscribing can tell a replayed result from an
  earlier turn apart from the one it is waiting for; see `CrowdControl.collect/2`.
  Returns `0` for a session that has not been prompted.
  """
  @spec current_turn(session()) :: non_neg_integer()
  def current_turn(session) do
    GenServer.call(session, :current_turn)
  end

  @doc """
  Subscribe the calling process to receive session messages.

  History is replayed first, then every control request still deferred, then
  the exit if the CLI has already exited.
  """
  @spec subscribe(session()) :: :ok
  def subscribe(session) do
    GenServer.call(session, {:subscribe, self()})
  end

  @doc """
  Get accumulated messages in chronological order.

  Retention is capped at `:max_messages` (default #{@default_max_messages}); once
  the cap is reached the oldest messages are dropped so the returned list is a
  bounded, newest-biased window. Live subscribers (see `subscribe/1`) receive
  every message regardless of this cap.
  """
  @spec get_messages(session()) :: [Protocol.message()]
  def get_messages(session) do
    GenServer.call(session, :get_messages)
  end

  @doc """
  Gracefully stop the session: destroy its sandbox, then exit.

  Returns once the backend's `destroy/1` has, so it waits as long as teardown
  takes; no client-side timeout cuts it short. That is bounded by the backend:
  a Kubernetes sandbox with drained sidecars waits out each Pod's termination
  grace before deleting its network policies, which can take most of a minute.

  Returns `{:error, {:cleanup_failed, reason}}` if the session's teardown
  failed, including teardown at EOF. The session still exits. A persistent
  backend leaves a cleanup-only record for a configured reaper to retry.
  """
  @spec stop(session()) :: :ok | {:error, {:cleanup_failed, term()}}
  def stop(session) do
    GenServer.call(session, :stop, :infinity)
  end

  @doc """
  Answer a pending CLI control request, typically one a callback deferred.

  `decision` is a `t:CrowdControl.Protocol.permission_decision/0` for
  `can_use_tool` and `{:ok, map} | {:error, message}` for any other subtype. A
  callback still running for the request is cancelled. An unknown (or already
  answered) `request_id` is a no-op returning `:ok`, so of a `respond/3` and a
  callback racing for one request the first answer wins.

  A decision of the wrong shape, or one that cannot be encoded as JSON (a pid,
  a tuple, ...), returns `{:error, {:invalid_decision, decision}}` and leaves
  the request pending.
  """
  @spec respond(session(), Protocol.request_id(), decision()) ::
          :ok | {:error, :unsupported | {:invalid_decision, term()}}
  def respond(session, request_id, decision) when is_binary(request_id) do
    GenServer.call(session, {:respond, request_id, decision})
  end

  @doc """
  Interrupt the turn in progress without killing the CLI. The CLI withdraws any
  pending permission request (`{:control_cancelled, id}`) and ends the turn
  with a result that `CrowdControl.Result.classify/1` reports as `:aborted`.

  Needs the `:interrupt` capability; see `control/3` for the return value.
  """
  @spec interrupt(session()) :: {:ok, map()} | {:error, term()}
  def interrupt(session),
    do: request(session, %{"subtype" => "interrupt"}, @control_timeout, :interrupt)

  @doc "Switch the model for later turns; `nil` resets it to the default. See `control/3`."
  @spec set_model(session(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def set_model(session, model) when is_binary(model) or is_nil(model),
    do:
      request(session, %{"subtype" => "set_model", "model" => model}, @control_timeout, :control)

  @doc """
  Switch the permission mode (`"default"`, `"acceptEdits"`, `"plan"`,
  `"bypassPermissions"`, ...). See `control/3`.

  The session's SDK tool gate follows the new mode only once the CLI accepts
  it. When the CLI answers with an error (or none arrives in time), the gate
  keeps its previous mode and this returns `{:error, _}`. For a tightening, such
  as `"bypassPermissions"` to `"default"`, that leaves the gate looser than
  asked, and the error reply may be forged by whatever can write to the CLI's
  control channel inside the sandbox. Treat a session whose tightening returned
  `{:error, _}` as untightened: retry, or stop it.
  """
  @spec set_permission_mode(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def set_permission_mode(session, mode) when is_binary(mode) do
    request(
      session,
      %{"subtype" => "set_permission_mode", "mode" => mode},
      @control_timeout,
      :control
    )
  end

  @doc """
  Send a host-originated control request and wait for the CLI's answer.

  `request` carries its `"subtype"`; the session mints the `request_id`
  (`req_<n>_<hex>`). Returns `{:ok, response}` or `{:error, message}` as the CLI
  answered, `{:error, :timeout}` after `timeout` ms, `{:error, {:write_failed,
  reason}}`, `{:error, :closed}` when the session tears down first,
  `{:error, {:invalid_request, request}}` for a request that cannot be encoded
  as JSON, or `{:error, :unsupported}` for an agent without the `:control`
  capability.
  """
  @spec control(session(), map(), timeout()) :: {:ok, map()} | {:error, term()}
  def control(session, %{"subtype" => subtype} = request, timeout \\ @control_timeout)
      when is_binary(subtype),
      do: request(session, request, timeout, :control)

  @doc """
  The CLI's MCP servers, each a map with `"name"`, `"status"` (`"connected"`,
  `"pending"`, `"failed"`, `"disabled"`), `"transport"`, `"scope"`,
  `"serverInfo"` and `"tools"` as the CLI reports them. See `control/3` for
  the errors; a reply without an `mcpServers` list is
  `{:error, {:invalid_reply, response}}`.
  """
  @spec mcp_status(session()) :: {:ok, [map()]} | {:error, term()}
  def mcp_status(session) do
    case request(session, %{"subtype" => "mcp_status"}, @control_timeout, :control) do
      {:ok, %{"mcpServers" => servers}} when is_list(servers) -> {:ok, servers}
      {:ok, response} -> {:error, {:invalid_reply, response}}
      {:error, _} = error -> error
    end
  end

  @doc "Enable or disable one of the CLI's MCP servers by name. See `control/3`."
  @spec mcp_toggle(session(), String.t(), boolean()) :: {:ok, map()} | {:error, term()}
  def mcp_toggle(session, server, enabled?) when is_binary(server) and is_boolean(enabled?) do
    request(
      session,
      %{"subtype" => "mcp_toggle", "serverName" => server, "enabled" => enabled?},
      @control_timeout,
      :control
    )
  end

  @doc """
  Reconnect one of the CLI's MCP servers by name. See `control/3`.

  An in-BEAM server from this session's `:sdk_mcp_servers` has no connection
  for the CLI to restart; naming one returns `{:error, :sdk_server}` without
  asking the CLI.
  """
  @spec mcp_reconnect(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def mcp_reconnect(session, server) when is_binary(server) do
    request(
      session,
      %{"subtype" => "mcp_reconnect", "serverName" => server},
      @control_timeout,
      :control
    )
  end

  @doc """
  Restore the files the agent changed since prompt number `turn` (see
  `current_turn/1`), or with `dry_run: true` only report what would change.

  The CLI addresses the prompt by its uuid (`CrowdControl.Protocol.prompt_uuid/2`),
  so a turn outside `1..current_turn(session)` is `{:error, :unknown_turn}`.
  The reply is the CLI's map, `canRewind`, `filesChanged`, `insertions` and
  `deletions`; without file checkpointing in the CLI it is `canRewind: false`
  with an `error`. See `control/3` for the other errors.
  """
  @spec rewind_files(session(), pos_integer(), keyword()) :: {:ok, map()} | {:error, term()}
  def rewind_files(session, turn, opts \\ []) when is_integer(turn) do
    dry_run = Keyword.get(opts, :dry_run, false)

    unless is_boolean(dry_run),
      do: raise(ArgumentError, ":dry_run must be a boolean, got: #{inspect(dry_run)}")

    request(session, {:rewind_files, turn, dry_run}, @control_timeout, :control)
  end

  @doc "Stop a background task (a `Task` subagent or a background shell) by id. See `control/3`."
  @spec stop_task(session(), String.t()) :: {:ok, map()} | {:error, term()}
  def stop_task(session, task_id) when is_binary(task_id) do
    request(
      session,
      %{"subtype" => "stop_task", "task_id" => task_id},
      @control_timeout,
      :control
    )
  end

  @doc """
  The CLI's settings as it sees them: the reply map (`"applied"`,
  `"effective"`). See `control/3`.
  """
  @spec get_settings(session()) :: {:ok, map()} | {:error, term()}
  def get_settings(session),
    do: request(session, %{"subtype" => "get_settings"}, @control_timeout, :control)

  @doc """
  The CLI control requests not yet answered, oldest first, or
  `{:error, :unsupported}` for an agent without the `:control` capability.
  """
  @spec pending_requests(session()) :: {:ok, [pending_request()]} | {:error, :unsupported}
  def pending_requests(session) do
    GenServer.call(session, :pending_requests)
  end

  defp request(session, request, timeout, capability) do
    GenServer.call(session, {:control, request, timeout, capability}, call_timeout(timeout))
  end

  # The session answers `{:error, :timeout}` itself; the call's own timeout is a
  # backstop for a session that cannot answer at all.
  defp call_timeout(:infinity), do: :infinity
  defp call_timeout(ms) when is_integer(ms) and ms >= 0, do: ms + 5_000

  # --- GenServer Callbacks ---

  @doc """
  Start a session that takes over a sandbox which outlived its previous session.

  `record` supplies the handle and, if the key is absent from the store, the
  cursor. An existing store record takes precedence over a caller's snapshot.
  Only one session on this node can hold the key.
  Returns `:ignore` for a record marked for cleanup.
  """
  @spec start_reattached(Store.t()) :: GenServer.on_start()
  def start_reattached(record) do
    start_attachment(record.key, record.handle, record)
  end

  @doc false
  def attached?(key), do: GenServer.whereis(attachment_name(key)) != nil

  defp attachment_name(key), do: {:via, Registry, {CrowdControl.SessionRegistry, key}}

  defp start_attachment(key, handle, supplied_record) do
    GenServer.start_link(__MODULE__, {:recover, key, handle, supplied_record},
      name: attachment_name(key)
    )
  end

  @impl true
  def init({:recover, key, live_handle, supplied_record}) do
    # The previous session could have advanced the cursor, or stopped cleanly,
    # since the sweep listed records. Read only after claiming the key.
    case Store.get(key) do
      {:ok, record} ->
        init({:reattach, %{record | handle: live_handle}})

      :error when is_nil(supplied_record) ->
        :ignore

      :error ->
        init({:reattach, %{supplied_record | opts: Store.scrub_opts(supplied_record.opts)}})
    end
  end

  # Applies both to a caller's snapshot and the record read after claiming the
  # key: teardown may have begun between inventory discovery and this start.
  def init({:reattach, %{cleanup_pending: true}}), do: :ignore

  def init({:reattach, record}) do
    backend = record.backend
    cursor = %{byte_offset: record.byte_offset, buffer: record.buffer}

    Logger.info(
      "Reattaching session #{record.key}: backend=#{inspect(backend)}, " <>
        "offset=#{record.byte_offset}, buffer=#{byte_size(record.buffer)}B"
    )

    with {:ok, handle} <- backend.reattach(record.handle, cursor),
         {:ok, reader} <- backend.start_reader(handle, self(), cursor) do
      resolved = Options.restore(record.opts)
      agent = resolved.agent

      state = %__MODULE__{
        agent: agent,
        backend: backend,
        backend_state: handle,
        reader: reader,
        store_key: record.key,
        owner: record.owner,
        session_id: record.session_id,
        persist?: Backend.reattachable?(backend),
        opts: record.opts,
        agent_opts: resolved.agent_opts,
        cost: get_in(record, [:control, :cost]),
        timeout: Keyword.get(resolved.session, :timeout, @default_timeout),
        max_prompt_size: Keyword.get(resolved.session, :max_prompt_size),
        max_line_bytes: bound_opt!(resolved.session, :max_line_bytes, @default_max_line_bytes),
        max_stream_bytes: Keyword.get(resolved.session, :max_stream_bytes),
        max_messages: bound_opt!(resolved.session, :max_messages, @default_max_messages),
        # The cursor is seeded here, in the state init/1 returns, which is
        # necessarily before any {:stdout_data, _} cast is processed -- the
        # GenServer does not touch its mailbox until init/1 has returned. So the
        # partial line is in place before the first resumed byte arrives, and
        # the two rejoin exactly.
        buffer: record.buffer,
        byte_offset: record.byte_offset,
        status: :running,
        control:
          resolved.control |> Control.new(agent) |> Control.restore(Map.get(record, :control))
      }

      # :reattach_control runs before any stdout cast, so the `initialize` is
      # written and the replayed lines are deduped against the restored set.
      state =
        state
        |> Turns.restore(Map.get(record, :control))
        |> Deadlines.restore_deadline()
        |> Deadlines.sync_idle()

      {:ok, Instrumentation.session_started(state), {:continue, :reattach_control}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # DynamicSupervisor serializes child starts. Acknowledge only the slot here;
  # Fleet still waits for provisioning and the CLI handshake before returning.
  def init({:launch, owner, ticket, opts}) do
    {:ok, :starting, {:continue, {:launch, owner, ticket, opts}}}
  end

  def init(opts) do
    with {:ok, state} <- prepare_session(opts),
         do: start_turn(Deadlines.schedule_timeout(state), opts)
  end

  defp prepare_session(public_opts) do
    # Resolve identity once before provisioning, so the record and sandbox
    # labels always agree (including an owner supplied in the backend tuple).
    store_key = Store.new_key()
    resolved = Options.resolve(public_opts, store_key)

    %{
      session: opts,
      backend: backend,
      backend_opts: backend_opts,
      agent: agent,
      agent_opts: agent_opts
    } = resolved

    persist? = Backend.reattachable?(backend)

    if persist? do
      {:ok, _} = Registry.register(CrowdControl.SessionRegistry, store_key, nil)
    end

    {executable, args, env} = agent.build_command(agent_opts)

    Logger.info(
      "Starting session: backend=#{inspect(backend)}, agent=#{inspect(agent)}, " <>
        "executable=#{executable}, model=#{agent_opts[:model] || "default"}"
    )

    # Bounds and callbacks are validated before provisioning so that a bad
    # option raises without having created (and leaked) a sandbox first.
    max_line_bytes = bound_opt!(opts, :max_line_bytes, @default_max_line_bytes)
    max_messages = bound_opt!(opts, :max_messages, @default_max_messages)
    control = Control.new(resolved.control, agent)
    meta = %{store_key: store_key, agent: agent, backend: backend}

    with :ok <- validate_initial_prompt(opts),
         :ok <- Agent.preflight(agent, backend, executable, env, agent_opts, backend_opts),
         {:ok, handle, reader} <-
           Lifecycle.start_backend(backend, backend_opts, executable, args, env, meta) do
      state = %__MODULE__{
        agent: agent,
        backend: backend,
        backend_state: handle,
        reader: reader,
        store_key: store_key,
        owner: resolved.owner,
        persist?: persist?,
        opts: Options.persisted(public_opts, resolved),
        agent_opts: agent_opts,
        timeout: Keyword.get(opts, :timeout, @default_timeout),
        max_prompt_size: Keyword.get(opts, :max_prompt_size),
        max_line_bytes: max_line_bytes,
        max_stream_bytes: Keyword.get(opts, :max_stream_bytes),
        max_messages: max_messages,
        control: control
      }

      {:ok, state}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  # A failed handshake is fatal, not something to discover via the inactivity
  # timeout minutes later: for omp it means no `get_state`, so no session id
  # and no `{:system_init, _}` ever.
  defp start_turn(state, opts) do
    # Publish the handle before a handshake or prompt can reach the sandbox.
    # If a write's outcome is unknown after a crash, recovery never repeats it.
    Recovery.persist(state)

    case Outbound.write_init_frames(state) do
      {:ok, state} ->
        maybe_prompt(Instrumentation.session_started(state), Keyword.get(opts, :prompt))

      {:error, reason} ->
        fail_start(state, reason)
    end
  end

  defp maybe_prompt(state, nil), do: {:ok, state}

  defp maybe_prompt(state, prompt) do
    case do_send_prompt(state, prompt) do
      {:ok, state} ->
        Recovery.persist(state)
        {:ok, state}

      {:error, reason, state} ->
        fail_start(state, reason)
    end
  end

  # init/1 returning :stop does not run terminate/2. A failed first write
  # has no subscribers yet, so return it to the starter after teardown.
  defp fail_start(state, reason) do
    destroy_backend(state)
    Instrumentation.session_stopped(state, reason)
    {:stop, reason}
  end

  @impl true
  def handle_call({:send_prompt, prompt}, _from, state) do
    case validate_prompt(prompt, state.max_prompt_size) do
      :ok ->
        case state.status do
          status when status in [:starting, :running] ->
            state = state |> accept_prompt(prompt) |> Deadlines.schedule_timeout()
            Recovery.persist(state)
            {:reply, :ok, state}

          # A result ends a *turn*, not the process: `omp --mode rpc` and
          # `claude --input-format stream-json` both keep reading stdin
          # afterwards. Rejecting here would make multi-turn conversations
          # impossible for every CLI that outlives its first result. Only an
          # exited subprocess (teardown attempted on EOF) is really terminal.
          :completed when is_nil(state.cleanup_result) ->
            state =
              %{state | status: :running} |> accept_prompt(prompt) |> Deadlines.schedule_timeout()

            Recovery.persist(state)
            {:reply, :ok, state}

          status ->
            {:reply, {:error, status}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:get_status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call(:current_turn, _from, state) do
    {:reply, state.prompt_seq, state}
  end

  def handle_call(:get_session_id, _from, state) do
    {:reply, state.session_id, state}
  end

  def handle_call({:subscribe, pid}, _from, state) do
    History.replay(state, pid)
    subscribers = Map.put_new_lazy(state.subscribers, pid, fn -> Process.monitor(pid) end)
    {:reply, :ok, %{state | subscribers: subscribers}}
  end

  def handle_call(:get_messages, _from, state) do
    {:reply, :queue.to_list(state.history.messages), state}
  end

  def handle_call(:stop, _from, state) do
    state = destroy_backend(state)
    {:stop, :normal, state.cleanup_result, state}
  end

  def handle_call({:respond, _id, _decision}, _from, %{control: %{capable?: false}} = state),
    do: {:reply, {:error, :unsupported}, state}

  def handle_call({:respond, request_id, decision}, _from, state) do
    # Validated and encoded before anything is written, so a decision the
    # CLI could not receive is the caller's error and the request stays open.
    with {key, entry} <- Control.find(state.control, request_id),
         reply when is_tuple(reply) <- Control.reply(entry, decision),
         {:ok, frame} <- Callbacks.encode_reply(state, request_id, reply) do
      state = state |> Callbacks.deliver(key, entry, reply, frame, :respond) |> settle()
      {:reply, :ok, state}
    else
      nil -> {:reply, :ok, state}
      _defer_invalid_or_unencodable -> {:reply, {:error, {:invalid_decision, decision}}, state}
    end
  end

  def handle_call({:control, request, timeout, capability}, from, state) do
    with true <- Agent.capable?(state.agent, capability) || {:error, :unsupported},
         {:ok, request} <- Outbound.wire_request(state, request) do
      {id, control} = Control.next_request_id(state.control)
      state = Control.put(state, control)

      with {:ok, frame} <- Control.encode_frame(state, {:request, id, request}),
           :ok <- Lifecycle.write_frame(state, frame) do
        {:noreply, Outbound.track(state, id, from, timeout, Outbound.requested_mode(request))}
      else
        :error -> {:reply, {:error, {:invalid_request, request}}, state}
        {:error, reason} -> {:reply, {:error, {:write_failed, reason}}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:pending_requests, _from, %{control: %{capable?: true} = control} = state),
    do: {:reply, {:ok, Control.list(control)}, state}

  def handle_call(:pending_requests, _from, state), do: {:reply, {:error, :unsupported}, state}

  @impl true
  def handle_cast({:collect, pid, tag}, state),
    do: {:noreply, Collectors.subscribe(state, pid, tag)}

  def handle_cast({:uncollect, tag}, state),
    do: {:noreply, Collectors.unsubscribe(state, tag)}

  def handle_cast({:stdout_data, data}, state) do
    case Output.consume(state, data) do
      {:error, :line_too_large} -> stop_line_too_large(state)
      {:error, :stream_too_large} -> stop_stream_too_large(state)
      %{} = state -> lines_consumed(state, byte_size(data))
    end
  end

  def handle_cast({:reader_error, :stream_too_large}, state), do: stop_stream_too_large(state)

  def handle_cast({:reader_error, reason}, state) do
    state = destroy_backend(state)
    History.broadcast(state, {:error, reason})
    {:stop, :normal, %{state | status: :error}}
  end

  def handle_cast({:reader_disconnected, reason}, %{persist?: true} = state) do
    # The reader closed its endpoint, not the sandbox. Leave the last
    # committed offset and handle for reattachment, including on terminate.
    state = shutdown_control(%{state | backend_state: nil, status: :error})
    History.broadcast(state, {:error, reason})
    {:stop, :normal, state}
  end

  def handle_cast(:eof, state) do
    exit_status =
      case Lifecycle.await_exit(state, 1_000) do
        {:ok, status} -> status
        _ -> nil
      end

    status = if exit_status == 0 or state.status == :completed, do: :completed, else: :error
    state = %{state | status: status, exit_status: exit_status}

    if status == :error do
      Logger.warning("Session exited with error, exit_status=#{inspect(exit_status)}")
    else
      Logger.info("Session completed, exit_status=#{inspect(exit_status)}")
    end

    # Destroy before broadcasting: a subscriber that receives {:exit, _} is
    # entitled to assume backend teardown has already run.
    state = destroy_backend(state)
    History.broadcast(state, {:exit, exit_status})
    {:noreply, state}
  end

  @impl true
  def handle_continue({:launch, owner, ticket, opts}, :starting) do
    CrowdControl.Fleet.launch(owner, ticket, fn -> prepare_launch(opts) end, fn state ->
      start_turn(Deadlines.schedule_timeout(state), opts)
    end)
  end

  def handle_continue(:dispatch_control, state) do
    {:noreply, state |> Callbacks.dispatch_received() |> settle()}
  end

  def handle_continue(:reattach_control, state) do
    state = Outbound.write_reattach_frames(state)

    if state.control.features? or map_size(state.control.pending) > 0 do
      state =
        state
        |> Recovery.answer_unrecoverable()
        |> Callbacks.dispatch_received()
        |> settle()

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:timeout, ref, :session_timeout}, %{timeout_ref: ref} = state) do
    state = Control.put(%{state | timeout_ref: nil}, %{state.control | turn_deadline_at: nil})
    on_deadline(state, :session_expired)
  end

  def handle_info({:timeout, ref, :idle_timeout}, %{control: %{idle_ref: ref}} = state),
    do: on_deadline(Control.put(state, %{state.control | idle_ref: nil}), :idle_expired)

  def handle_info({:timeout, ref, :interrupt_grace}, %{control: %{grace_ref: ref}} = state) do
    Logger.warning("Session produced no result within interrupt_grace after its deadline")
    expire(state, state.control.deadline_reason)
  end

  def handle_info({:timeout, ref, {:permission_timeout, key}}, state) do
    with ^ref <- Map.get(state.control.permission_timers, key),
         {:ok, _entry} <- Map.fetch(state.control.pending, key) do
      Logger.warning("Permission request #{elem(key, 0)} timed out; denying")

      state
      |> Callbacks.answer(key, {:permission, {:deny, "permission timed out"}}, :timeout)
      |> settle()
      |> noreply()
    else
      _stale -> {:noreply, state}
    end
  end

  def handle_info({:timeout, ref, {:control_timeout, id}}, state) do
    case Map.fetch(state.control.outbound, id) do
      {:ok, %{timer: ^ref}} -> state |> Outbound.timeout(id) |> settle() |> noreply()
      _stale -> {:noreply, state}
    end
  end

  # A timer cancelled after it had already fired: its ref no longer matches.
  def handle_info({:timeout, _ref, _stale}, state), do: {:noreply, state}

  def handle_info({:control_result, key, result}, state) do
    state
    |> Callbacks.take_task(key)
    |> Callbacks.result(key, result)
    |> settle()
    |> noreply()
  end

  def handle_info({{:collector_down, tag}, _ref, :process, _pid, _reason}, state),
    do: {:noreply, Collectors.unsubscribe(state, tag)}

  def handle_info({:DOWN, ref, :process, pid, _}, state)
      when :erlang.map_get(pid, state.subscribers) == ref do
    {:noreply, %{state | subscribers: Map.delete(state.subscribers, pid)}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Enum.find(state.control.tasks, fn {_key, {_pid, mref}} -> mref == ref end) do
      nil ->
        {:noreply, state}

      {key, _task} ->
        state |> Callbacks.take_task(key) |> Callbacks.down(key, reason) |> settle() |> noreply()
    end
  end

  # A late reply to a timed-out call, for example, is not a session failure.
  def handle_info(message, state) do
    Logger.debug("Session ignored an unexpected message: #{inspect(message, limit: 10)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, :starting), do: :ok

  def terminate(reason, state) do
    if state.persist? and not Lifecycle.clean_exit?(reason) do
      # Don't let a callback exception destroy a recoverable sandbox. Its
      # last committed cursor, not this process's in-flight state, is durable.
      shutdown_control(state)
    else
      destroy_backend(state)
    end

    Instrumentation.session_stopped(state, reason)
    :ok
  end

  # --- Private ---

  # Match GenServer.start_link's argument-error result without terminating a
  # running GenServer and logging its startup options in an OTP crash report.
  defp prepare_launch(opts) do
    prepare_session(opts)
  rescue
    error in ArgumentError -> {:stop, {error, __STACKTRACE__}}
  end

  # These two options are resource-exhaustion guards, and Erlang term ordering
  # puts every number below every atom -- so `byte_size(x) > nil` is always
  # false and `max(nil, 0)` is nil. Passing nil (the shape you get straight out
  # of an unset `Application.get_env/2`) would therefore switch the guard OFF
  # silently, which is the exact opposite of what the caller intended. Treat nil
  # as "unset" and fall back to the default; reject anything else loudly.
  defp bound_opt!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n >= 0 ->
        n

      nil ->
        default

      other ->
        raise ArgumentError,
              "#{inspect(key)} must be a non-negative integer or nil, got: #{inspect(other)}"
    end
  end

  defp validate_initial_prompt(opts) do
    case Keyword.fetch(opts, :prompt) do
      :error -> :ok
      {:ok, prompt} -> validate_prompt(prompt, Keyword.get(opts, :max_prompt_size))
    end
  end

  defp validate_prompt(prompt, _max) when not is_binary(prompt), do: {:error, :invalid_prompt}

  defp validate_prompt(prompt, max) do
    cond do
      not String.valid?(prompt) -> {:error, :invalid_prompt}
      String.contains?(prompt, <<0>>) -> {:error, :invalid_prompt}
      is_integer(max) and byte_size(prompt) > max -> {:error, :prompt_too_large}
      true -> :ok
    end
  end

  # A prompt accepted while the deadline's interrupt grace runs starts a new
  # turn with a fresh deadline; the old grace timer must not destroy it.
  defp accept_prompt(state, prompt) do
    state = Deadlines.clear_grace(state)

    case do_send_prompt(state, prompt) do
      {:ok, state} ->
        state

      {:error, reason, state} ->
        Logger.error("Session could not write prompt: #{inspect(reason)}")
        History.broadcast(state, {:error, reason})
        state
    end
  end

  defp do_send_prompt(state, prompt) do
    turn = state.prompt_seq + 1

    opts =
      Keyword.put(state.agent_opts, :prompt_uuid, Protocol.prompt_uuid(state.store_key, turn))

    encoded = state.agent.encode_prompt(prompt, state.prompt_seq, opts)
    # Reserve the turn even on an ambiguous write; never reuse its UUID.
    state = %{state | prompt_seq: turn, history: %{state.history | evicted_result: nil}}

    case Lifecycle.write_frame(state, encoded) do
      :ok -> {:ok, state |> Instrumentation.turn_started() |> Deadlines.sync_idle()}
      {:error, reason} -> {:error, {:write_failed, reason}, state}
    end
  end

  # Clearing :backend_state is what keeps teardown idempotent across the four
  # paths that can reach it (:eof, :stop, :session_timeout, terminate/2) --
  # backends are required to tolerate a repeat destroy/1 anyway, but not calling
  # it twice is cheaper and keeps the "already torn down" state explicit.
  defp destroy_backend(%{backend_state: nil} = state), do: state

  defp destroy_backend(state) do
    result =
      if state.persist? do
        Cleanup.run(state.backend, state.backend_state, state.store_key, state.owner)
      else
        Cleanup.destroy(state.backend, state.backend_state, state.store_key)
      end

    state = shutdown_control(%{state | backend_state: nil})

    case result do
      :ok ->
        %{state | cleanup_result: :ok}

      {:error, reason} ->
        # EOF leaves this process alive for history reads. It can no longer
        # checkpoint or drive the sandbox, so don't block a cleanup retry.
        if state.persist?, do: Registry.unregister(CrowdControl.SessionRegistry, state.store_key)
        History.broadcast(state, {:error, :cleanup_failed})
        %{state | cleanup_result: {:error, {:cleanup_failed, reason}}}
    end
  end

  defp stop_stream_too_large(state) do
    Logger.error(
      "Session stream exceeded max_stream_bytes=#{state.max_stream_bytes}; destroying sandbox"
    )

    state = destroy_backend(%{state | buffer: ""})
    History.broadcast(state, {:error, :stream_too_large})
    {:stop, :normal, %{state | status: :error}}
  end

  defp stop_line_too_large(state) do
    Logger.error(
      "Session line exceeded max_line_bytes=#{state.max_line_bytes}; killing subprocess"
    )

    state = destroy_backend(%{state | buffer: ""})
    History.broadcast(state, {:error, :line_too_large})
    {:stop, :normal, %{state | status: :error}}
  end

  defp lines_consumed(%{fatal: nil} = state, delivered) do
    # Persist before dispatch: a control request received in this chunk is on
    # record before any callback runs, so a crash in between re-runs it from
    # the record, and a crash before this point replays the line instead.
    # Either way it is never lost.
    state = Deadlines.sync_timer(state)
    Recovery.persist(state)

    if Backend.reader_acks?(state.backend), do: send(state.reader, {:cc_ack, delivered})

    noreply(state)
  end

  defp lines_consumed(state, _delivered), do: stop_fatal(state)

  defp stop_fatal(state) do
    Logger.error("Session stopping: #{inspect(state.fatal)}")
    state = destroy_backend(state)
    History.broadcast(state, {:error, state.fatal})
    {:stop, :normal, %{state | status: :error}}
  end

  defp noreply(state) do
    if Control.dispatchable?(state.control),
      do: {:noreply, state, {:continue, :dispatch_control}},
      else: {:noreply, state}
  end

  # After any change to the pending set: the turn timer follows it, and the
  # record follows both.
  defp settle(state) do
    state = Deadlines.sync_timer(state)
    Recovery.persist(state)
    state
  end

  # An agent that can stop a turn gets the chance to: `interrupt` first, and
  # the destructive path only if no result follows within the grace period.
  # The idle timer only runs with a prompt in flight, so it may interrupt even
  # when an earlier result left the status `:completed`.
  defp on_deadline(%{control: control} = state, reason) do
    interruptible? =
      control.interrupt_grace > 0 and is_nil(control.grace_ref) and
        (state.status != :completed or reason == :idle_expired)

    if interruptible? do
      {id, control} = Control.next_request_id(state.control)
      control = %{control | deadline_reason: reason}
      state = Control.put(state, control)

      frame =
        state.agent.encode_control({:request, id, %{"subtype" => "interrupt"}}, state.agent_opts)

      case Lifecycle.write_frame(state, frame) do
        :ok ->
          Logger.warning(
            "#{deadline_message(state, reason)}; interrupting (grace #{control.interrupt_grace}ms)"
          )

          grace = :erlang.start_timer(control.interrupt_grace, self(), :interrupt_grace)

          {:noreply,
           state |> Control.put(%{control | grace_ref: grace}) |> Deadlines.cancel_idle()}

        {:error, _reason} ->
          expire(state, reason)
      end
    else
      expire(state, reason)
    end
  end

  defp deadline_message(state, :idle_expired),
    do: "Session produced no output for #{state.control.idle_timeout}ms"

  defp deadline_message(state, _session_expired), do: "Session turn exceeded #{state.timeout}ms"

  defp expire(state, reason) do
    Logger.warning("#{deadline_message(state, reason)}; destroying it")
    state = destroy_backend(state)
    History.broadcast(state, {:timeout, reason})
    {:stop, :normal, %{state | status: :error}}
  end

  # Teardown: every callback is cancelled and every waiter answered, so nothing
  # outlives the CLI it was talking to.
  defp shutdown_control(%{control: control} = state) do
    Enum.each(control.tasks, fn {_key, task} -> Callbacks.stop_callback_task(task) end)
    Enum.each(control.permission_timers, fn {_key, timer} -> Deadlines.cancel_timer(timer) end)
    Deadlines.cancel_timer(control.grace_ref)
    Deadlines.cancel_timer(control.idle_ref)

    Enum.each(control.outbound, fn {_id, %{from: from, timer: timer}} ->
      Deadlines.cancel_timer(timer)
      if is_tuple(from), do: GenServer.reply(from, {:error, :closed})
    end)

    Control.put(state, %{
      control
      | pending: %{},
        outbound: %{},
        tasks: %{},
        permission_timers: %{},
        grace_ref: nil,
        idle_ref: nil,
        reconciling: false
    })
  end
end
