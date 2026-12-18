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
      `{module, config}` tuple whose config is merged into these opts. Defaults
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

  alias CrowdControl.{
    Agent,
    Backend,
    Cleanup,
    CLI,
    Protocol,
    RateLimit,
    Result,
    SdkMcp,
    Store,
    Telemetry
  }

  alias CrowdControl.Backend.Shell
  alias CrowdControl.Session.{Collectors, Control}

  @default_timeout 300_000
  # 1 MiB, matching the `maxFrameBytes` omp advertises in its ready frame. A
  # lower cap would destroy a session over a frame omp considers legal, which
  # is a worse failure than the 48 KiB of extra headroom this costs.
  @default_max_line_bytes 1_048_576
  @default_max_messages 10_000

  # The host-side wait for a control request's answer; the CLI has none.
  @control_timeout 60_000
  # How long a reattached session waits for its `initialize` reply before it
  # falls back to the permission requests it persisted.
  @reattach_reply_timeout 60_000
  @version_check_timeout 10_000
  # How far back an echoed uuid is looked up when it matches no open turn;
  # Claude Code caps a result's `user_message_uuids` at 64.
  @late_turns 64

  # Control opts a reattached session needs at top level of its record; see
  # persisted_opts/2.
  @control_opts [
    :can_use_tool,
    :hooks,
    :sdk_mcp_servers,
    :on_control_request,
    :permission_timeout,
    :interrupt_grace,
    :max_pending_control,
    :reattach_reply_timeout
  ]

  defstruct [
    :agent,
    :backend,
    :backend_state,
    :reader,
    :session_id,
    :store_key,
    :owner,
    :opts,
    # The backend-merged option list. `:opts` is what gets persisted and
    # re-derived from; `:agent_opts` is what the adapter's framing callbacks
    # see, so an option written inside a `{Backend, config}` tuple reaches
    # them the same way it already reaches build_command/1.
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
    # Set by a line that ends the session (a too-old CLI); consume_lines stops.
    :fatal,
    # Total cost reported by the previous result, for the per-turn delta.
    :last_cost_usd,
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
    # still waiting for theirs. Persisted with `prompt_seq` (see persist/1).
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
      agent = Agent.resolve(record.opts)
      # The record holds the scrubbed opts, `backend: {mod, config}` tuple
      # included, so merging them again yields what init/1 ran with, minus the
      # credentials. Control opts given inside the tuple live there too.
      {_backend, merged} = Backend.resolve(record.opts)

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
        agent_opts: merged,
        timeout: Keyword.get(record.opts, :timeout, @default_timeout),
        max_prompt_size: Keyword.get(record.opts, :max_prompt_size),
        max_line_bytes: bound_opt!(record.opts, :max_line_bytes, @default_max_line_bytes),
        max_stream_bytes: Keyword.get(record.opts, :max_stream_bytes),
        max_messages: bound_opt!(record.opts, :max_messages, @default_max_messages),
        # The cursor is seeded here, in the state init/1 returns, which is
        # necessarily before any {:stdout_data, _} cast is processed -- the
        # GenServer does not touch its mailbox until init/1 has returned. So the
        # partial line is in place before the first resumed byte arrives, and
        # the two rejoin exactly.
        buffer: record.buffer,
        byte_offset: record.byte_offset,
        status: :running,
        control: merged |> Control.new(agent) |> Control.restore(Map.get(record, :control))
      }

      # :reattach_control runs before any stdout cast, so the `initialize` is
      # written and the replayed lines are deduped against the restored set.
      state =
        state
        |> restore_turns(Map.get(record, :control))
        |> restore_deadline()
        |> sync_idle()

      {:ok, session_started(state), {:continue, :reattach_control}}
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
    with {:ok, state} <- prepare_session(opts), do: start_turn(schedule_timeout(state), opts)
  end

  defp prepare_session(opts) do
    {backend, backend_opts} = Backend.resolve(opts)

    # Minted before provisioning so the sandbox can be labelled with it. See
    # CrowdControl.Store's "Two different ids" -- this is not the CLI's id.
    store_key = Store.new_key()
    persist? = Backend.reattachable?(backend)

    if persist? do
      {:ok, _} = Registry.register(CrowdControl.SessionRegistry, store_key, nil)
    end

    backend_opts = Keyword.put(backend_opts, :session_key, store_key)

    # This MUST be resolved the same way the backend resolves the owner it stamps
    # onto the sandbox. If the record's owner and the sandbox's label can differ,
    # the reaper sees live sandboxes with no matching record and destroys every
    # one of them as an orphan.
    owner = backend_opts[:owner] || Store.owner_id()
    backend_opts = Keyword.put(backend_opts, :owner, owner)

    agent = Agent.resolve(backend_opts)

    # Pin the resolved module into the opts the store persists, so a reattached
    # session cannot re-derive a *different* adapter from a backend config that
    # is no longer in scope.
    opts = Keyword.put(opts, :agent, agent)

    {executable, args, env} = agent.build_command(backend_opts)

    Logger.info(
      "Starting session: backend=#{inspect(backend)}, agent=#{inspect(agent)}, " <>
        "executable=#{executable}, model=#{backend_opts[:model] || "default"}"
    )

    # Bounds and callbacks are validated before provisioning so that a bad
    # option raises without having created (and leaked) a sandbox first.
    max_line_bytes = bound_opt!(opts, :max_line_bytes, @default_max_line_bytes)
    max_messages = bound_opt!(opts, :max_messages, @default_max_messages)
    control = Control.new(backend_opts, agent)
    meta = %{store_key: store_key, agent: agent, backend: backend}

    with :ok <- validate_initial_prompt(opts),
         :ok <- check_cli_version(backend, control, executable, env, backend_opts),
         {:ok, handle, reader} <-
           start_backend(backend, backend_opts, executable, args, env, meta) do
      state = %__MODULE__{
        agent: agent,
        backend: backend,
        backend_state: handle,
        reader: reader,
        store_key: store_key,
        owner: owner,
        persist?: persist?,
        opts: persisted_opts(opts, backend_opts),
        agent_opts: backend_opts,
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

  # The opts a reattach starts from, computed once rather than per store write.
  # Control opts may have come from inside `backend: {mod, config}`; they are
  # lifted to the top level so the record names them wherever they were given
  # (they are MFA-only, so plain data -- see Control.check_extra_args!/2).
  # Then the whole list, tuple included, is scrubbed of credentials.
  defp persisted_opts(opts, backend_opts) do
    opts
    |> Keyword.merge(Keyword.take(backend_opts, @control_opts))
    |> Store.scrub_opts()
  end

  # A failed handshake is fatal, not something to discover via the inactivity
  # timeout minutes later: for omp it means no `get_state`, so no session id
  # and no `{:system_init, _}` ever.
  defp start_turn(state, opts) do
    # Publish the handle before a handshake or prompt can reach the sandbox.
    # If a write's outcome is unknown after a crash, recovery never repeats it.
    persist(state)

    case write_init_frames(state) do
      {:ok, state} -> maybe_prompt(session_started(state), Keyword.get(opts, :prompt))
      {:error, reason} -> fail_start(state, reason)
    end
  end

  defp maybe_prompt(state, nil), do: {:ok, state}

  defp maybe_prompt(state, prompt) do
    case do_send_prompt(state, prompt) do
      {:ok, state} ->
        persist(state)
        {:ok, state}

      {:error, reason, state} ->
        fail_start(state, reason)
    end
  end

  # init/1 returning :stop does not run terminate/2. A failed first write
  # has no subscribers yet, so return it to the starter after teardown.
  defp fail_start(state, reason) do
    destroy_backend(state)
    session_stopped(state, reason)
    {:stop, reason}
  end

  # provision -> exec -> start_reader, tearing down whatever was created if a
  # later step fails. Without the destroy/1 on the error paths, a backend that
  # provisions a billed sandbox and then fails to exec would leak it silently.
  defp start_backend(backend, opts, executable, args, env, meta) do
    with {:ok, handle} <- provision(backend, opts, meta),
         {:ok, handle} <- exec_or_destroy(backend, handle, executable, args, env, opts),
         {:ok, reader} <- reader_or_destroy(backend, handle, opts) do
      {:ok, handle, reader}
    end
  end

  defp provision(backend, opts, meta) do
    Telemetry.span([:crowd_control, :backend, :provision], meta, fn ->
      result = backend.provision(opts)
      {result, Map.put(meta, :result, if(match?({:ok, _}, result), do: :ok, else: :error))}
    end)
  end

  defp exec_or_destroy(backend, handle, executable, args, env, opts) do
    case backend.exec(handle, executable, args, env) do
      {:ok, handle} -> {:ok, handle}
      {:error, reason} -> destroy_and_return(backend, handle, reason, opts)
    end
  end

  defp reader_or_destroy(backend, handle, opts) do
    case backend.start_reader(handle, self(), Backend.new_cursor()) do
      {:ok, reader} -> {:ok, reader}
      {:error, reason} -> destroy_and_return(backend, handle, reason, opts)
    end
  end

  defp destroy_and_return(backend, handle, reason, opts) do
    if Backend.reattachable?(backend) do
      Cleanup.run(backend, handle, opts[:session_key], opts[:owner])
    else
      Cleanup.destroy(backend, handle, opts[:session_key])
    end

    {:error, reason}
  end

  # A local CLI can be asked its version before anything exists, so a too-old
  # one fails the start instead of failing mid-session. Remote CLIs live in the
  # sandbox image and are checked at `system/init` instead.
  defp check_cli_version(Backend.Local, %Control{features?: true}, executable, env, opts) do
    case local_cli_version(executable, probe_env(env, opts)) do
      {:ok, have} ->
        version_gate(have)

      :unknown ->
        Logger.warning("Could not read the Claude Code version; skipping the version gate")
        :ok
    end
  end

  defp check_cli_version(_backend, _control, _executable, _env, _opts), do: :ok

  # The probe runs the same binary the session is about to spawn, so it gets
  # the same release scrub `CrowdControl.Backend.Local` applies: `System.cmd/3`
  # only adds to the inherited environment, so each scrubbed name is unset
  # (`{name, nil}`) and the release-free `PATH` exported. An explicit `:env`
  # entry still wins, as under Local. Anything but `release_env: :inherit`
  # scrubs; Local refuses an unknown value at provision.
  defp probe_env(env, opts) do
    scrub =
      case Keyword.get(opts, :release_env, :scrub) do
        :inherit ->
          %{}

        _scrub ->
          {unset, path} = Shell.release_scrub(System.get_env())
          scrubbed = Map.new(unset, &{&1, nil})
          if path, do: Map.put(scrubbed, "PATH", path), else: scrubbed
      end

    scrub |> Map.merge(env) |> Map.to_list()
  end

  # `:unknown` (no binary, no Claude Code banner, a hang) skips the gate: the
  # spawn then fails, or system/init decides.
  #
  # sobelow_skip because `executable` is what the agent adapter's
  # `build_command/1` resolved, the binary `start_backend/6` spawns next
  # anyway, run with a literal `--version` and no shell: there is nothing to
  # inject into, and CI.System flags any System.cmd/3 whose command is a variable.
  # sobelow_skip ["CI.System"]
  defp local_cli_version(executable, env) do
    task =
      Task.async(fn ->
        try do
          System.cmd(executable, ["--version"], stderr_to_stdout: true, env: env)
        rescue
          _ in [ErlangError, ArgumentError] -> :error
        end
      end)

    with {:ok, {output, 0}} <-
           Task.yield(task, @version_check_timeout) || Task.shutdown(task, :brutal_kill),
         [_, have] <- Regex.run(~r/(\d+\.\d+\.\d+\S*)\s+\(Claude Code\)/, output) do
      {:ok, have}
    else
      _ -> :unknown
    end
  end

  defp version_gate(have) do
    need = CLI.min_version()

    case Version.parse(have) do
      {:ok, version} ->
        if Version.compare(version, need) == :lt,
          do: {:error, {:cli_version, have, need}},
          else: :ok

      :error ->
        Logger.warning("Unparsable Claude Code version #{inspect(have)}; skipping the gate")
        :ok
    end
  end

  @impl true
  def handle_call({:send_prompt, prompt}, _from, state) do
    case validate_prompt(prompt, state.max_prompt_size) do
      :ok ->
        case state.status do
          status when status in [:starting, :running] ->
            state = state |> accept_prompt(prompt) |> schedule_timeout()
            persist(state)
            {:reply, :ok, state}

          # A result ends a *turn*, not the process: `omp --mode rpc` and
          # `claude --input-format stream-json` both keep reading stdin
          # afterwards. Rejecting here would make multi-turn conversations
          # impossible for every CLI that outlives its first result. Only an
          # exited subprocess (teardown attempted on EOF) is really terminal.
          :completed when is_nil(state.cleanup_result) ->
            state = %{state | status: :running} |> accept_prompt(prompt) |> schedule_timeout()
            persist(state)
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
    replay_history(state, pid)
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
         {:ok, frame} <- encode_reply(state, request_id, reply) do
      state = state |> deliver(key, entry, reply, frame, :respond) |> settle()
      {:reply, :ok, state}
    else
      nil -> {:reply, :ok, state}
      _defer_invalid_or_unencodable -> {:reply, {:error, {:invalid_decision, decision}}, state}
    end
  end

  def handle_call({:control, request, timeout, capability}, from, state) do
    with true <- Agent.capable?(state.agent, capability) || {:error, :unsupported},
         {:ok, request} <- wire_request(state, request) do
      {id, control} = Control.next_request_id(state.control)
      state = put_control(state, control)

      with {:ok, frame} <- encode_frame(state, {:request, id, request}),
           :ok <- write_frame(state, frame) do
        {:noreply, track_outbound(state, id, from, timeout, requested_mode(request))}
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
    buffer = state.buffer <> data
    {lines, remainder} = Protocol.split_lines(buffer)

    cond do
      byte_size(remainder) > state.max_line_bytes ->
        stop_line_too_large(state)

      exceeds_stream_cap?(state, byte_size(data)) ->
        stop_stream_too_large(state)

      true ->
        # Where the first complete line starts in the CLI's output: the partial
        # line carried over sits at the end of every byte delivered so far. A
        # control request is keyed by this offset, which is the same however
        # the bytes were chunked -- so a replayed request is recognisable.
        line_offset = state.byte_offset - byte_size(state.buffer)

        # Both halves of the cursor advance here, in one clause. `byte_offset`
        # counts every byte the reader has delivered; `buffer` is the partial line
        # among them that has not been consumed yet. Reattach reads from the
        # offset and prepends the buffer, so a line split across a crash rejoins
        # exactly -- which only holds if these two can never disagree.
        state = %{
          state
          | buffer: remainder,
            byte_offset: state.byte_offset + byte_size(data)
        }

        # Any bytes are a sign of life, keep_alive included, which
        # consume_lines/3 drops before anything else would see it.
        state
        |> reset_idle()
        |> consume_lines(lines, line_offset)
        |> lines_consumed(byte_size(data))
    end
  end

  def handle_cast({:reader_error, :stream_too_large}, state), do: stop_stream_too_large(state)

  def handle_cast({:reader_error, reason}, state) do
    state = destroy_backend(state)
    broadcast(state, {:error, reason})
    {:stop, :normal, %{state | status: :error}}
  end

  def handle_cast({:reader_disconnected, reason}, %{persist?: true} = state) do
    # The reader closed its endpoint, not the sandbox. Leave the last
    # committed offset and handle for reattachment, including on terminate.
    state = shutdown_control(%{state | backend_state: nil, status: :error})
    broadcast(state, {:error, reason})
    {:stop, :normal, state}
  end

  def handle_cast(:eof, state) do
    exit_status =
      case await_exit(state, 1_000) do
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
    broadcast(state, {:exit, exit_status})
    {:noreply, state}
  end

  @impl true
  def handle_continue({:launch, owner, ticket, opts}, :starting) do
    CrowdControl.Fleet.launch(owner, ticket, fn -> prepare_launch(opts) end, fn state ->
      start_turn(schedule_timeout(state), opts)
    end)
  end

  def handle_continue(:dispatch_control, state) do
    {:noreply, state |> dispatch_received() |> settle()}
  end

  def handle_continue(:reattach_control, %{control: control} = state) do
    if control.features? or map_size(control.pending) > 0 do
      state =
        state
        |> write_reattach_frames()
        |> answer_unrecoverable()
        |> dispatch_received()
        |> settle()

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:timeout, ref, :session_timeout}, %{timeout_ref: ref} = state) do
    state = put_control(%{state | timeout_ref: nil}, %{state.control | turn_deadline_at: nil})
    on_deadline(state, :session_expired)
  end

  def handle_info({:timeout, ref, :idle_timeout}, %{control: %{idle_ref: ref}} = state),
    do: on_deadline(put_control(state, %{state.control | idle_ref: nil}), :idle_expired)

  def handle_info({:timeout, ref, :interrupt_grace}, %{control: %{grace_ref: ref}} = state) do
    Logger.warning("Session produced no result within interrupt_grace after its deadline")
    expire(state, state.control.deadline_reason)
  end

  def handle_info({:timeout, ref, {:permission_timeout, key}}, state) do
    with ^ref <- Map.get(state.control.permission_timers, key),
         {:ok, _entry} <- Map.fetch(state.control.pending, key) do
      Logger.warning("Permission request #{elem(key, 0)} timed out; denying")

      state
      |> answer(key, {:permission, {:deny, "permission timed out"}}, :timeout)
      |> settle()
      |> noreply()
    else
      _stale -> {:noreply, state}
    end
  end

  def handle_info({:timeout, ref, {:control_timeout, id}}, state) do
    case Map.fetch(state.control.outbound, id) do
      {:ok, %{timer: ^ref}} -> state |> outbound_timeout(id) |> settle() |> noreply()
      _stale -> {:noreply, state}
    end
  end

  # A timer cancelled after it had already fired: its ref no longer matches.
  def handle_info({:timeout, _ref, _stale}, state), do: {:noreply, state}

  def handle_info({:control_result, key, result}, state) do
    state
    |> take_task(key)
    |> callback_result(key, result)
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
        state |> take_task(key) |> callback_down(key, reason) |> settle() |> noreply()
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
    if state.persist? and not clean_exit?(reason) do
      # Don't let a callback exception destroy a recoverable sandbox. Its
      # last committed cursor, not this process's in-flight state, is durable.
      shutdown_control(state)
    else
      destroy_backend(state)
    end

    session_stopped(state, reason)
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

  # Every write to the CLI goes through here, so a failure is always seen.
  @spec write_frame(t(), iodata()) :: :ok | {:error, term()}
  defp write_frame(%{backend_state: nil}, _frame), do: {:error, :closed}
  defp write_frame(state, frame), do: state.backend.write(state.backend_state, frame)

  # Handshake frames the CLI needs before it will behave (omp's `get_state`,
  # which is what makes a session id observable). Written before the initial
  # prompt so the id lands first, exactly where Claude Code emits its own
  # system/init.
  @spec write_init_frames(t()) :: {:ok, t()} | {:error, term()}
  defp write_init_frames(state) do
    state.agent.init_frames(state.agent_opts)
    |> Enum.reduce_while({:ok, state}, fn frame, {:ok, acc} ->
      case write_frame(acc, frame) do
        :ok -> {:cont, {:ok, track_init_frame(acc, frame)}}
        {:error, reason} -> {:halt, {:error, {:handshake_failed, reason}}}
      end
    end)
  end

  # A prompt accepted while the deadline's interrupt grace runs starts a new
  # turn with a fresh deadline; the old grace timer must not destroy it.
  defp accept_prompt(state, prompt) do
    state = clear_grace(state)

    case do_send_prompt(state, prompt) do
      {:ok, state} ->
        state

      {:error, reason, state} ->
        Logger.error("Session could not write prompt: #{inspect(reason)}")
        broadcast(state, {:error, reason})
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

    case write_frame(state, encoded) do
      :ok -> {:ok, state |> turn_started() |> sync_idle()}
      {:error, reason} -> {:error, {:write_failed, reason}, state}
    end
  end

  defp await_exit(%{backend_state: nil}, _timeout), do: :timeout

  defp await_exit(state, timeout), do: state.backend.await_exit(state.backend_state, timeout)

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
        broadcast(state, {:error, :cleanup_failed})
        %{state | cleanup_result: {:error, {:cleanup_failed, reason}}}
    end
  end

  # Persistence is skipped entirely for backends that cannot reattach -- a store
  # write per stdout chunk is real overhead, and Backend.Local has nothing to
  # reattach to. A torn-down session must not write either, or a late callback
  # result would resurrect the record destroy_backend/1 just deleted.
  defp persist(%{persist?: false}), do: :ok
  defp persist(%{backend_state: nil}), do: :ok

  defp persist(state) do
    Store.put(
      state.store_key,
      Store.build(
        key: state.store_key,
        session_id: state.session_id,
        backend: state.backend,
        # Both the handle and the opts are scrubbed of credentials before they
        # touch the store -- a record can outlive the VM on disk, and nothing
        # about reattaching needs an API key. `state.opts` was scrubbed once,
        # by persisted_opts/2 (or came scrubbed from a record).
        handle: Backend.scrub(state.backend, state.backend_state),
        byte_offset: state.byte_offset,
        buffer: state.buffer,
        opts: state.opts,
        owner: state.owner,
        control: state.control |> Control.to_store() |> Map.put(:turns, persisted_turns(state))
      )
    )
  end

  # Turn numbers live on the session, not in Control, but ride in the same
  # Map.get-tolerant control map: a record written before they existed
  # restores as turn 0, as every reattach did before.
  defp persisted_turns(state),
    do: %{prompt_seq: state.prompt_seq, attributed: state.attributed_seq}

  defp restore_turns(state, %{turns: %{prompt_seq: seq, attributed: attributed}})
       when is_integer(seq) and is_integer(attributed),
       do: %{state | prompt_seq: seq, attributed_seq: attributed}

  defp restore_turns(state, _control), do: state

  # A remote sandbox writes its output to a file that grows without bound. The
  # cap destroys the sandbox rather than rotating the file: rotation would
  # invalidate every persisted byte offset and silently corrupt resume, which is
  # the precise failure the offset cursor exists to prevent. `nil` = unbounded.
  defp exceeds_stream_cap?(%{max_stream_bytes: nil}, _added), do: false

  defp exceeds_stream_cap?(state, added) do
    state.byte_offset + added > state.max_stream_bytes
  end

  defp stop_stream_too_large(state) do
    Logger.error(
      "Session stream exceeded max_stream_bytes=#{state.max_stream_bytes}; destroying sandbox"
    )

    state = destroy_backend(%{state | buffer: ""})
    broadcast(state, {:error, :stream_too_large})
    {:stop, :normal, %{state | status: :error}}
  end

  defp stop_line_too_large(state) do
    Logger.error(
      "Session line exceeded max_line_bytes=#{state.max_line_bytes}; killing subprocess"
    )

    state = destroy_backend(%{state | buffer: ""})
    broadcast(state, {:error, :line_too_large})
    {:stop, :normal, %{state | status: :error}}
  end

  defp lines_consumed(%{fatal: nil} = state, delivered) do
    # Persist before dispatch: a control request received in this chunk is on
    # record before any callback runs, so a crash in between re-runs it from
    # the record, and a crash before this point replays the line instead.
    # Either way it is never lost.
    state = sync_timer(state)
    persist(state)

    if Backend.reader_acks?(state.backend), do: send(state.reader, {:cc_ack, delivered})

    noreply(state)
  end

  defp lines_consumed(state, _delivered), do: stop_fatal(state)

  defp stop_fatal(state) do
    Logger.error("Session stopping: #{inspect(state.fatal)}")
    state = destroy_backend(state)
    broadcast(state, {:error, state.fatal})
    {:stop, :normal, %{state | status: :error}}
  end

  defp consume_lines(state, lines, offset) do
    {state, _offset} =
      Enum.reduce_while(lines, {state, offset}, fn line, {acc, at} ->
        acc = if line == "", do: acc, else: handle_message(acc, acc.agent.decode_line(line), at)

        if acc.fatal,
          do: {:halt, {acc, at}},
          else: {:cont, {acc, at + byte_size(line) + 1}}
      end)

    state
  end

  # Control frames first: none of them is history a subscriber replays.
  defp handle_message(
         %{control: %{capable?: true}} = state,
         {:control_request, id, subtype, request},
         offset
       ),
       do: receive_request(state, id, subtype, request, offset)

  defp handle_message(state, {:control_response, id, result, envelope}, _offset),
    do: receive_response(state, id, result, envelope)

  defp handle_message(state, {:control_cancel, id}, _offset), do: cancel_request(state, id)

  # "receivers must ignore it": accumulating heartbeats would fill
  # :max_messages during a long-held control request.
  defp handle_message(state, :keep_alive, _offset), do: state

  # Claude Code reports each uuid-carrying prompt's progress (queued, started,
  # ...). The session sends every prompt with a uuid, so passing these on would
  # add frames to every subscriber and to `:max_messages` that no caller asked
  # for; the result is what ends a turn.
  defp handle_message(state, {:command_lifecycle, _frame}, _offset), do: state

  defp handle_message(state, message, _offset), do: handle_message(state, message)

  defp handle_message(state, {:invalid_json, raw}) do
    Logger.debug("Session received non-JSON line: #{inspect(String.slice(raw, 0, 200))}")
    state
  end

  defp handle_message(state, {:system_init, %{"session_id" => sid} = frame} = msg) do
    case init_version_gate(state, frame) do
      :ok ->
        state = accumulate(%{state | session_id: sid, status: :running}, msg)
        broadcast(state, msg)
        state

      {:error, reason} ->
        %{state | fatal: reason}
    end
  end

  # Every result carries the turn it belongs to. `subscribe/1` replays history,
  # so without this a collector attaching during turn 2 matches turn 1's
  # replayed result and returns stale data instantly. The turn is the prompt
  # whose uuid the CLI echoed; without an echo it is `prompt_seq`, the newest
  # prompt written.
  defp handle_message(state, {:result, subtype, map}) do
    {state, map} = attribute(state, map)
    msg = {:result, subtype, map}
    state = state |> clear_grace() |> end_turn() |> turn_stopped(msg)
    state = accumulate(%{state | status: :completed}, msg)
    broadcast(state, msg)
    state
  end

  defp handle_message(state, {:rate_limit, frame} = msg) do
    {:ok, rate_limit} = RateLimit.from_event(frame)

    Telemetry.execute(
      [:crowd_control, :rate_limit],
      %{system_time: System.system_time()},
      Map.put(meta(state), :rate_limit, rate_limit)
    )

    state = accumulate(state, msg)
    broadcast(state, msg)
    state
  end

  defp handle_message(state, msg) do
    state = accumulate(state, msg)
    broadcast(state, msg)
    state
  end

  # Prompts written since the last attributed one are the candidates, so a
  # session hashes one or two turns per result, not its whole history. An echo
  # that matches none of them is a late answer to an earlier turn -- one an
  # echo-less result (an interrupted turn) already counted as answered -- and
  # is looked up among the last `@late_turns` turns before giving up. Only a
  # result with no usable echo falls back to the newest prompt.
  #
  # The result comes from output the sandbox can write to: `"turn"` and
  # `"turns"` are always the session's own, never whatever the line carried.
  defp attribute(state, map) do
    echoed = echoed_uuids(map)
    open = attributed_turns(state, echoed, state.attributed_seq + 1, state.prompt_seq)

    late =
      if open == [] and MapSet.size(echoed) > 0,
        do:
          attributed_turns(
            state,
            echoed,
            state.attributed_seq - @late_turns + 1,
            state.attributed_seq
          ),
        else: []

    case open ++ late do
      [] ->
        attributed = max(state.attributed_seq, state.prompt_seq)
        map = map |> Map.delete("turns") |> Map.put("turn", state.prompt_seq)
        {%{state | attributed_seq: attributed}, map}

      turns ->
        turn = List.last(turns)
        attributed = max(state.attributed_seq, turn)

        {%{state | attributed_seq: attributed},
         Map.merge(map, %{"turn" => turn, "turns" => turns})}
    end
  end

  # Claude Code 2.1.292 sends both fields; either may be the one an older or
  # newer CLI keeps. One set, so a forged line with a huge list costs one pass.
  defp echoed_uuids(map) do
    list = if is_list(map["user_message_uuids"]), do: map["user_message_uuids"], else: []
    single = map["user_message_uuid"]

    for uuid <- [single | list], is_binary(uuid), into: MapSet.new(), do: uuid
  end

  defp attributed_turns(state, echoed, from, to) do
    if MapSet.size(echoed) == 0 do
      []
    else
      for turn <- max(from, 1)..to//1,
          MapSet.member?(echoed, Protocol.prompt_uuid(state.store_key, turn)),
          do: turn
    end
  end

  # Only a session using control features depends on the protocol floor.
  defp init_version_gate(%{control: %{features?: true}}, %{"claude_code_version" => have})
       when is_binary(have),
       do: version_gate(have)

  defp init_version_gate(_state, _init), do: :ok

  defp accumulate(%{max_messages: 0} = state, msg), do: remember_evicted(state, msg)

  defp accumulate(%{history: %{count: count} = history, max_messages: count} = state, msg) do
    {{:value, dropped}, messages} = :queue.out(history.messages)
    history = %{history | messages: :queue.in(msg, messages)}
    remember_evicted(%{state | history: history}, dropped)
  end

  defp accumulate(%{history: history} = state, msg) do
    history = %{history | messages: :queue.in(msg, history.messages), count: history.count + 1}
    %{state | history: history}
  end

  defp remember_evicted(
         %{prompt_seq: turn, history: %{evicted_result: nil} = history} = state,
         {:result, _, %{"turn" => turn}} = msg
       ),
       do: %{state | history: %{history | evicted_result: msg}}

  defp remember_evicted(state, _msg), do: state

  defp broadcast(state, message) do
    Enum.each(state.subscribers, fn {pid, _ref} ->
      send(pid, {:crowd_control, self(), message})
    end)

    Collectors.broadcast(state.collectors, message)
  end

  # Broadcasts are fire-and-forget, so a subscriber that attaches after the CLI
  # has already produced output would never see it -- and a caller waiting on a
  # `{:result, _, _}` that was emitted a moment too early would block until its
  # own deadline. Replaying the accumulated history (and the exit, if it has
  # already happened) makes subscribe/1 safe to call at any point in the
  # session's life. Deferred control requests are replayed too: after a
  # reattach they are the only way a new subscriber learns of them.
  defp replay_history(state, pid) do
    state.history.messages
    |> :queue.to_list()
    |> Enum.each(&send(pid, {:crowd_control, self(), &1}))

    for {{id, _offset}, %{status: :deferred} = entry} <- Control.ordered(state.control) do
      send(pid, {:crowd_control, self(), {:control_request, id, entry.subtype, entry.request}})
    end

    if match?({:error, _}, state.cleanup_result) do
      send(pid, {:crowd_control, self(), {:error, :cleanup_failed}})
    end

    if state.cleanup_result do
      send(pid, {:crowd_control, self(), {:exit, state.exit_status}})
    end

    :ok
  end

  # --- Control protocol: inbound requests ---

  defp put_control(state, control), do: %{state | control: control}

  defp noreply(state) do
    if Control.dispatchable?(state.control),
      do: {:noreply, state, {:continue, :dispatch_control}},
      else: {:noreply, state}
  end

  # After any change to the pending set: the turn timer follows it, and the
  # record follows both.
  defp settle(state) do
    state = sync_timer(state)
    persist(state)
    state
  end

  defp receive_request(state, id, subtype, request, offset) do
    control = state.control

    cond do
      # The same line replayed from the capture, or a duplicate delivery of a
      # request still in flight (the ids are unique among in-flight requests).
      Map.has_key?(control.pending, {id, offset}) or Control.find(control, id) ->
        Logger.debug("Session ignored a repeated control request #{id}")
        state

      map_size(control.pending) >= control.max_pending ->
        refuse_over_cap(state, id, %{subtype: subtype, request: request, status: :received})

      true ->
        add_request(state, {id, offset}, subtype, request)
    end
  end

  # The capture is writable from inside the sandbox, so requests can be forged
  # in bulk; past the cap they are answered at once and never persisted, which
  # bounds both memory and Store writes.
  defp refuse_over_cap(state, id, entry) do
    reply = Control.failure(entry, "too many pending control requests")

    case encode_reply(state, id, reply) do
      {:ok, frame} -> write_reply(state, id, entry, frame)
      :error -> :ok
    end

    decision_event(state, id, entry, reply, :cap)

    if state.control.cap_logged_turn == state.prompt_seq do
      state
    else
      Logger.warning(
        "Session has #{state.control.max_pending} control requests pending " <>
          "(max_pending_control); refusing more this turn"
      )

      put_control(state, %{state.control | cap_logged_turn: state.prompt_seq})
    end
  end

  defp add_request(state, key, subtype, request) do
    entry = %{subtype: subtype, request: request, status: :received}
    put_control(state, %{state.control | pending: Map.put(state.control.pending, key, entry)})
  end

  defp dispatch_received(state) do
    Enum.reduce(Control.dispatchable(state.control), state, fn {key, entry}, acc ->
      dispatch(acc, key, entry)
    end)
  end

  defp dispatch(state, key, %{subtype: "can_use_tool"} = entry) do
    case state.control.can_use_tool do
      nil -> answer(state, key, unsupported(entry), :callback)
      callback -> state |> start_callback(key, entry, callback) |> arm_permission_timer(key)
    end
  end

  defp dispatch(state, key, %{subtype: "hook_callback"} = entry) do
    callback_id = entry.request["callback_id"]

    case Map.fetch(state.control.hooks, callback_id) do
      {:ok, callback} ->
        start_callback(state, key, entry, callback)

      :error ->
        reply = {:response, {:error, "unknown hook callback: #{inspect(callback_id)}"}}
        answer(state, key, reply, :callback)
    end
  end

  defp dispatch(state, key, %{subtype: "mcp_message", request: request} = entry) do
    case Map.fetch(state.control.sdk_servers, request["server_name"]) do
      {:ok, server} ->
        dispatch_mcp(state, key, entry, server, request["message"])

      :error ->
        error =
          SdkMcp.error_response(
            Control.jsonrpc_id(request),
            -32_601,
            "Server #{inspect(request["server_name"])} not found"
          )

        answer(state, key, Control.mcp_reply(error), :callback)
    end
  end

  defp dispatch(state, key, entry) do
    case state.control.on_control_request do
      nil -> answer(state, key, unsupported(entry), :callback)
      callback -> start_callback(state, key, entry, callback)
    end
  end

  # Only a tool call runs user code, and only one the gate lets through; the
  # rest of MCP is answered inline.
  defp dispatch_mcp(state, key, entry, server, %{"method" => "tools/call"} = message) do
    case Control.gate(state.control, entry, entry.request["server_name"], message) do
      {:ok, control, entry} ->
        control = %{control | pending: Map.put(control.pending, key, entry)}

        state
        |> put_control(control)
        |> start_task(key, fn -> SdkMcp.handle(server, message) end)

      {:refused, tool_name} ->
        Logger.warning(
          "Session refused an unapproved SDK tool call #{elem(key, 0)}: #{inspect(tool_name)}"
        )

        error =
          SdkMcp.error_response(
            Control.jsonrpc_id(entry.request),
            -32_001,
            "tool call not approved"
          )

        answer(state, key, Control.mcp_reply(error), :gate)
    end
  end

  defp dispatch_mcp(state, key, _entry, server, message),
    do: answer(state, key, Control.mcp_reply(SdkMcp.handle(server, message)), :callback)

  # The CLI's own wording for a subtype nobody handles, so it never waits.
  defp unsupported(entry),
    do: {:response, {:error, "Unsupported control request subtype: #{entry.subtype}"}}

  defp start_callback(state, {id, _offset} = key, entry, callback) do
    # Bound outside the closure, so the task copies the request and not the
    # whole session state.
    request = entry.request

    context = %{
      session: self(),
      store_key: state.store_key,
      request_id: id,
      subtype: entry.subtype
    }

    start_task(state, key, fn -> Control.call(callback, request, context) end)
  end

  # Under CallbackSupervisor rather than in the session: a callback may block on
  # a human, and the session has to keep reading stdout meanwhile. Monitored,
  # not linked, so a crash becomes an answer instead of taking the session down.
  defp start_task(state, key, fun) do
    session = self()

    case Task.Supervisor.start_child(CrowdControl.CallbackSupervisor, fn ->
           run_callback(session, key, fun)
         end) do
      {:ok, pid} ->
        control = state.control
        ref = Process.monitor(pid)

        put_control(state, %{
          control
          | tasks: Map.put(control.tasks, key, {pid, ref}),
            pending: Map.update!(control.pending, key, &%{&1 | status: :dispatched})
        })

      {:error, reason} ->
        Logger.error("Session could not start a control callback: #{inspect(reason)}")

        answer(
          state,
          key,
          Control.failure(state.control.pending[key], "callback crashed"),
          :callback
        )
    end
  end

  # The task runs the user's code in a linked inner process and watches the
  # session, so the callback dies with its session however the session dies.
  # A session killed outright never reaches terminate/2 (it does not trap
  # exits), and a reattached one runs its unanswered requests again: without
  # this a blocked callback would live on beside its replacement. The task
  # traps exits so a cancel (terminate_child) reaches the inner process too.
  #
  # The inner process is a bare spawn_link, so it inherits no `$callers`; it is
  # given the task's own chain instead, which Task.Supervisor started as
  # `[session]`, so the callback sees `[task, session]`. Mox and Ecto sandbox
  # allowances granted to the session reach the user's callback. Those granted
  # to whoever started the session don't: a GenServer has no `$callers` of its
  # own, so the chain stops at the session.
  defp run_callback(session, key, fun) do
    Process.flag(:trap_exit, true)
    session_ref = Process.monitor(session)
    task = self()
    callers = [task | Process.get(:"$callers", [])]

    inner =
      spawn_link(fn ->
        Process.put(:"$callers", callers)
        send(task, {:callback_done, self(), capture(fun)})
      end)

    receive do
      {:callback_done, ^inner, {:ok, result}} -> send(session, {:control_result, key, result})
      # Re-raised as the task's own exit, so the session sees the crash.
      {:callback_done, ^inner, {:crashed, reason}} -> exit(reason)
      {:EXIT, ^inner, reason} -> exit(reason)
      {:DOWN, ^session_ref, :process, _pid, _reason} -> stop_inner(inner, :shutdown)
      {:EXIT, _supervisor, reason} -> stop_inner(inner, reason)
    end
  end

  defp capture(fun) do
    {:ok, fun.()}
  catch
    :error, reason ->
      {:crashed, {Exception.normalize(:error, reason, __STACKTRACE__), __STACKTRACE__}}

    :exit, reason ->
      {:crashed, reason}

    :throw, value ->
      {:crashed, {{:nocatch, value}, __STACKTRACE__}}
  end

  @spec stop_inner(pid(), term()) :: no_return()
  defp stop_inner(inner, reason) do
    Process.exit(inner, :kill)
    exit(reason)
  end

  defp arm_permission_timer(state, key) do
    control = state.control

    case {control.permission_timeout, Map.fetch(control.pending, key)} do
      {ms, {:ok, _entry}} when is_integer(ms) ->
        timer = :erlang.start_timer(ms, self(), {:permission_timeout, key})

        put_control(state, %{
          control
          | permission_timers: Map.put(control.permission_timers, key, timer)
        })

      _infinite_or_answered ->
        state
    end
  end

  defp take_task(state, key) do
    case Map.pop(state.control.tasks, key) do
      {nil, _tasks} ->
        state

      {{_pid, ref}, tasks} ->
        Process.demonitor(ref, [:flush])
        put_control(state, %{state.control | tasks: tasks})
    end
  end

  defp callback_result(state, key, result) do
    case Map.fetch(state.control.pending, key) do
      # Answered or withdrawn while the callback ran.
      :error ->
        state

      {:ok, %{subtype: "mcp_message"}} ->
        answer(state, key, Control.mcp_reply(result), :callback)

      {:ok, entry} ->
        case Control.reply(entry, result) do
          :defer ->
            defer(state, key, entry)

          :invalid ->
            failure = Control.failure(entry, "invalid callback decision")

            # The decision itself may carry tool input or secrets: not logged.
            Logger.error(
              "Control callback for #{elem(key, 0)} (#{entry.subtype}) returned an " <>
                "invalid decision; answering #{Control.behavior(failure)}"
            )

            answer(state, key, failure, :callback)

          reply ->
            answer(state, key, reply, :callback)
        end
    end
  end

  defp callback_down(state, key, reason) do
    case Map.fetch(state.control.pending, key) do
      :error ->
        state

      {:ok, entry} ->
        Logger.error("Control callback for #{elem(key, 0)} crashed: #{inspect(reason)}")

        message =
          if entry.subtype == "mcp_message", do: "tool call crashed", else: "callback crashed"

        answer(state, key, Control.failure(entry, message), :callback)
    end
  end

  defp defer(state, {id, _offset} = key, entry) do
    control = state.control
    broadcast(state, {:control_request, id, entry.subtype, entry.request})

    put_control(state, %{
      control
      | pending: Map.put(control.pending, key, %{entry | status: :deferred})
    })
  end

  # Writes the answer and forgets the request. A second answer for an id the
  # CLI already settled is harmless ("a requester ignores responses for
  # request_ids it is not waiting on"), so recovery may answer twice.
  defp answer(state, {id, _offset} = key, reply, source) do
    entry = Map.fetch!(state.control.pending, key)
    {reply, frame} = encode_answer(state, id, entry, reply)
    deliver(state, key, entry, reply, frame, source)
  end

  defp deliver(state, {id, _offset} = key, entry, reply, frame, source) do
    write_reply(state, id, entry, frame)
    decision_event(state, id, entry, reply, source)
    state = drop_entry(state, key)
    put_control(state, Control.answered(state.control, entry, reply))
  end

  # A decision the CLI cannot receive (a tuple or pid inside it, a malformed
  # permission update, a tool result holding either) must not crash the
  # session -- terminate/2 would destroy the sandbox -- so it becomes the
  # failure answer for its request.
  defp encode_answer(state, id, entry, reply) do
    case encode_reply(state, id, reply) do
      {:ok, frame} ->
        {reply, frame}

      :error ->
        message =
          if entry.subtype == "mcp_message",
            do: "tool returned an unencodable result",
            else: "unencodable decision"

        failure = Control.failure(entry, message)

        Logger.error(
          "Control answer for #{id} (#{entry.subtype}) cannot be encoded as JSON; " <>
            "answering #{Control.behavior(failure)}"
        )

        # Built from the request's own decoded JSON, so it always encodes.
        {:ok, frame} = encode_reply(state, id, failure)
        {failure, frame}
    end
  end

  defp write_reply(state, id, entry, frame) do
    case write_frame(state, frame) do
      :ok ->
        :ok

      # A transport with a frame limit (Docker exec argv): the CLI still gets an
      # answer, an MCP error instead of a tool result it cannot receive.
      {:error, :frame_too_large} when entry.subtype == "mcp_message" ->
        Logger.warning("MCP response for #{id} exceeds the backend's frame limit")

        error =
          SdkMcp.error_response(
            Control.jsonrpc_id(entry.request),
            -32_603,
            "tool result too large for the session's transport"
          )

        {:ok, fallback} = encode_reply(state, id, Control.mcp_reply(error))

        state
        |> write_frame(fallback)
        |> write_failed(state)

      error ->
        write_failed(error, state)
    end
  end

  defp write_failed(:ok, _state), do: :ok

  defp write_failed({:error, reason}, state) do
    Logger.error("Session could not write a control answer: #{inspect(reason)}")
    broadcast(state, {:error, {:write_failed, reason}})
  end

  defp encode_reply(state, id, {:permission, decision}),
    do: encode_frame(state, {:permission, id, decision})

  defp encode_reply(state, id, {:response, result}),
    do: encode_frame(state, {:response, id, result})

  # The adapters encode with `JSON.encode!/1`, which raises on a term JSON has
  # no form for; every frame built from caller data goes through here instead.
  defp encode_frame(state, message) do
    {:ok, state.agent.encode_control(message, state.agent_opts)}
  rescue
    _ in [
      Elixir.Protocol.UndefinedError,
      ArgumentError,
      FunctionClauseError,
      ErlangError
    ] ->
      :error
  end

  defp drop_entry(state, key) do
    control = state.control
    {task, tasks} = Map.pop(control.tasks, key)
    stop_callback_task(task)
    {timer, timers} = Map.pop(control.permission_timers, key)
    cancel_timer(timer)

    put_control(state, %{
      control
      | pending: Map.delete(control.pending, key),
        tasks: tasks,
        permission_timers: timers
    })
  end

  defp stop_callback_task(nil), do: :ok

  defp stop_callback_task({pid, ref}) do
    Process.demonitor(ref, [:flush])
    _ = Task.Supervisor.terminate_child(CrowdControl.CallbackSupervisor, pid)
    :ok
  end

  defp cancel_timer(nil), do: :ok

  defp cancel_timer(ref) do
    _ = Process.cancel_timer(ref)
    :ok
  end

  # The CLI no longer needs an answer (interrupt, or answered elsewhere).
  defp cancel_request(state, id) do
    case Control.find(state.control, id) do
      nil ->
        state

      {key, entry} ->
        decision_event(state, id, entry, :cancel, :cancel)
        state = drop_entry(state, key)
        broadcast(state, {:control_cancelled, id})
        state
    end
  end

  # --- Control protocol: host-originated requests ---

  # `mode` is the mode a `set_permission_mode` asks for; once the CLI accepts
  # it, the SDK tool gate follows (bypassPermissions pre-approves every tool).
  defp track_outbound(state, id, from, timeout, mode \\ nil) do
    timer =
      if is_integer(timeout), do: :erlang.start_timer(timeout, self(), {:control_timeout, id})

    outbound = Map.put(state.control.outbound, id, %{from: from, timer: timer, mode: mode})
    put_control(state, %{state.control | outbound: outbound})
  end

  defp requested_mode(%{"subtype" => "set_permission_mode", "mode" => mode}) when is_binary(mode),
    do: mode

  defp requested_mode(_request), do: nil

  # The wire form of a host request, for the ones only the session can build
  # (a turn's uuid needs the store key) or must refuse (the CLI rejects a
  # reconnect of an SDK server, which has no connection to restart).
  defp wire_request(state, {:rewind_files, turn, dry_run}) do
    if turn in 1..state.prompt_seq//1 do
      {:ok,
       %{
         "subtype" => "rewind_files",
         "user_message_id" => Protocol.prompt_uuid(state.store_key, turn),
         "dryRun" => dry_run
       }}
    else
      {:error, :unknown_turn}
    end
  end

  defp wire_request(state, %{"subtype" => "mcp_reconnect", "serverName" => name} = request) do
    if Map.has_key?(state.control.sdk_servers, name),
      do: {:error, :sdk_server},
      else: {:ok, request}
  end

  defp wire_request(_state, request), do: {:ok, request}

  # Registers a written handshake frame's request id, so its reply is consumed
  # (and a rejection logged) rather than dropped unread.
  defp track_init_frame(state, frame) do
    case control_request_id(frame) do
      nil -> state
      id -> track_outbound(state, id, :init, :infinity)
    end
  end

  # The id of a control request among an adapter's opaque handshake frames.
  defp control_request_id(frame) do
    case JSON.decode(IO.iodata_to_binary(frame)) do
      {:ok, %{"type" => "control_request", "request_id" => id}} when is_binary(id) -> id
      _other -> nil
    end
  end

  defp receive_response(state, id, result, envelope) do
    case Map.pop(state.control.outbound, id) do
      # Not ours, or answered after we stopped waiting.
      {nil, _outbound} ->
        state

      {%{from: from, timer: timer} = sent, outbound} ->
        cancel_timer(timer)
        control = %{state.control | outbound: outbound}

        control =
          if match?({:ok, _}, result), do: Control.set_mode(control, sent.mode), else: control

        route_response(put_control(state, control), from, result, envelope)
    end
  end

  defp route_response(state, :init, {:error, message}, _envelope) do
    Logger.warning("CLI rejected initialize: #{message}")
    state
  end

  defp route_response(state, :init, _result, _envelope), do: state
  defp route_response(state, :reattach, result, envelope), do: reconcile(state, result, envelope)

  defp route_response(state, from, result, _envelope) do
    GenServer.reply(from, result)
    state
  end

  defp outbound_timeout(state, id) do
    {%{from: from}, outbound} = Map.pop(state.control.outbound, id)
    state = put_control(state, %{state.control | outbound: outbound})

    case from do
      :reattach ->
        Logger.warning("No reply to initialize after reattach; using the persisted requests")
        finish_reconcile(state)

      :init ->
        state

      from ->
        GenServer.reply(from, {:error, :timeout})
        state
    end
  end

  # --- Control protocol: reattach recovery ---

  # `initialize` again, with the same hook ids and SDK servers. Its reply lists
  # the permission requests the CLI is still waiting on.
  defp write_reattach_frames(state) do
    state.agent
    |> Agent.reattach_frames(state.agent_opts)
    |> Enum.reduce(state, &write_reattach_frame/2)
  end

  # A control request among them is awaited: until its reply arrives,
  # permission requests are not dispatched (see reconcile/3).
  defp write_reattach_frame(frame, state) do
    with :ok <- write_frame(state, frame),
         id when is_binary(id) <- control_request_id(frame) do
      timeout = Keyword.get(state.opts, :reattach_reply_timeout, @reattach_reply_timeout)
      state = track_outbound(state, id, :reattach, timeout)
      put_control(state, %{state.control | reconciling: true})
    else
      nil ->
        state

      {:error, reason} ->
        Logger.warning("Session could not write reattach frame: #{inspect(reason)}")
        state
    end
  end

  # A tool call whose first run may or may not have completed is not re-run
  # unless the tool says that is safe; the model gets an error it can act on.
  defp answer_unrecoverable(state) do
    unrecoverable =
      for {key, %{subtype: "mcp_message", status: :received} = entry} <-
            Control.ordered(state.control),
          not mcp_idempotent?(state, entry),
          do: {key, entry}

    Enum.reduce(unrecoverable, state, fn {key, entry}, acc ->
      error =
        SdkMcp.error_response(
          Control.jsonrpc_id(entry.request),
          -32_603,
          "host restarted; call state unknown"
        )

      answer(acc, key, Control.mcp_reply(error), :callback)
    end)
  end

  defp mcp_idempotent?(state, %{request: request}) do
    case Map.fetch(state.control.sdk_servers, request["server_name"]) do
      {:ok, server} -> SdkMcp.idempotent?(server, request["message"])
      # Answered with "not found" by dispatch, which is safe to repeat.
      :error -> true
    end
  end

  # `pending_permission_requests` is the CLI's own pending set, so it decides
  # which permission requests are still open: persisted ones it no longer lists
  # were settled (or withdrawn) while we were down, and listed ones we never
  # persisted arrived after the last write. Without the field (an older CLI, or
  # an error) the persisted set stands.
  defp reconcile(state, {:ok, _response}, %{"pending_permission_requests" => frames})
       when is_list(frames) do
    live =
      for frame <- frames,
          is_map(frame),
          {:control_request, id, "can_use_tool", request} <- [Protocol.classify(frame)],
          do: {id, request}

    live_ids = MapSet.new(live, &elem(&1, 0))

    settled =
      for {{id, _offset}, %{subtype: "can_use_tool"}} <- state.control.pending,
          not MapSet.member?(live_ids, id),
          do: id

    state = Enum.reduce(settled, state, &cancel_request(&2, &1))

    state =
      Enum.reduce(live, state, fn {id, request}, acc ->
        if Control.find(acc.control, id),
          do: acc,
          else: add_request(acc, {id, nil}, "can_use_tool", request)
      end)

    finish_reconcile(state)
  end

  defp reconcile(state, _result, _envelope), do: finish_reconcile(state)

  defp finish_reconcile(state), do: put_control(state, %{state.control | reconciling: false})

  # --- Timers ---

  defp now_ms, do: System.system_time(:millisecond)

  defp schedule_timeout(%{timeout: nil} = state), do: state
  defp schedule_timeout(%{timeout: :infinity} = state), do: state

  defp schedule_timeout(%{timeout: timeout} = state) when is_integer(timeout) do
    if state.timeout_ref, do: Process.cancel_timer(state.timeout_ref)
    state = %{state | timeout_ref: nil}

    # A new turn while a permission request is still open starts paused.
    if Control.blocked?(state.control) do
      put_control(state, %{state.control | paused_remaining_ms: timeout, turn_deadline_at: nil})
    else
      arm_deadline(state, timeout)
    end
  end

  # `turn_deadline_at` is wall-clock, not monotonic: it is persisted, and a
  # monotonic reading means nothing in another VM.
  defp arm_deadline(state, ms) do
    ref = :erlang.start_timer(ms, self(), :session_timeout)
    put_control(%{state | timeout_ref: ref}, %{state.control | turn_deadline_at: now_ms() + ms})
  end

  # Both turn timers follow the pending set.
  defp sync_timer(state), do: state |> sync_deadline() |> sync_idle()

  # The turn timer stops while a human holds the turn, and resumes with what was
  # left once nothing blocks it. Driven only by the pending set, so it is
  # recomputed rather than counted.
  defp sync_deadline(%{control: control} = state) do
    blocked = Control.blocked?(control)

    cond do
      blocked and is_reference(state.timeout_ref) ->
        # `false` means it already fired; that message no longer matches
        # `timeout_ref`, and the deadline resumes as already due.
        remaining =
          case Process.cancel_timer(state.timeout_ref) do
            ms when is_integer(ms) -> ms
            _fired -> 0
          end

        put_control(%{state | timeout_ref: nil}, %{
          control
          | paused_remaining_ms: remaining,
            turn_deadline_at: nil
        })

      not blocked and is_integer(control.paused_remaining_ms) ->
        state
        |> put_control(%{control | paused_remaining_ms: nil})
        |> arm_deadline(control.paused_remaining_ms)

      true ->
        state
    end
  end

  # A reattached session keeps the deadline its turn already had: time spent
  # with the host down counts, so a crash loop cannot extend a turn forever.
  # sync_timer/1 then pauses it again if a restored request still blocks, or
  # resumes a paused remainder that nothing blocks any more.
  defp restore_deadline(%{control: control} = state) do
    cond do
      not is_integer(state.timeout) ->
        state

      is_integer(control.paused_remaining_ms) ->
        sync_timer(state)

      is_integer(control.turn_deadline_at) ->
        state
        |> arm_deadline(max(control.turn_deadline_at - now_ms(), 0))
        |> sync_timer()

      true ->
        schedule_timeout(state)
    end
  end

  # The idle timer runs only while a prompt awaits its result and nothing else
  # explains the silence: no permission request is pending, and no interrupt
  # grace is already running. Recomputed, never paused: an answered permission
  # request or a reattach starts a fresh `idle_timeout`.
  defp sync_idle(%{control: %{idle_timeout: nil}} = state), do: state

  defp sync_idle(%{control: control} = state) do
    idle? =
      state.prompt_seq > state.attributed_seq and not is_nil(state.backend_state) and
        is_nil(control.grace_ref) and not Control.blocked?(control)

    cond do
      not idle? -> cancel_idle(state)
      is_nil(control.idle_ref) -> arm_idle(state)
      true -> state
    end
  end

  # Output arrived: an armed timer starts over. An unarmed one stays unarmed
  # until sync_idle/1 decides.
  defp reset_idle(%{control: %{idle_ref: nil}} = state), do: state
  defp reset_idle(state), do: state |> cancel_idle() |> arm_idle()

  defp arm_idle(%{control: control} = state) do
    ref = :erlang.start_timer(control.idle_timeout, self(), :idle_timeout)
    put_control(state, %{control | idle_ref: ref})
  end

  defp cancel_idle(%{control: %{idle_ref: nil}} = state), do: state

  defp cancel_idle(%{control: control} = state) do
    cancel_timer(control.idle_ref)
    put_control(state, %{control | idle_ref: nil})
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
      state = put_control(state, control)

      frame =
        state.agent.encode_control({:request, id, %{"subtype" => "interrupt"}}, state.agent_opts)

      case write_frame(state, frame) do
        :ok ->
          Logger.warning(
            "#{deadline_message(state, reason)}; interrupting (grace #{control.interrupt_grace}ms)"
          )

          grace = :erlang.start_timer(control.interrupt_grace, self(), :interrupt_grace)
          {:noreply, state |> put_control(%{control | grace_ref: grace}) |> cancel_idle()}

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
    broadcast(state, {:timeout, reason})
    {:stop, :normal, %{state | status: :error}}
  end

  defp clear_grace(%{control: %{grace_ref: nil}} = state), do: state

  defp clear_grace(%{control: control} = state) do
    cancel_timer(control.grace_ref)
    put_control(state, %{control | grace_ref: nil})
  end

  defp end_turn(state), do: put_control(state, Control.end_turn(state.control))

  # Teardown: every callback is cancelled and every waiter answered, so nothing
  # outlives the CLI it was talking to.
  defp shutdown_control(%{control: control} = state) do
    Enum.each(control.tasks, fn {_key, task} -> stop_callback_task(task) end)
    Enum.each(control.permission_timers, fn {_key, timer} -> cancel_timer(timer) end)
    cancel_timer(control.grace_ref)
    cancel_timer(control.idle_ref)

    Enum.each(control.outbound, fn {_id, %{from: from, timer: timer}} ->
      cancel_timer(timer)
      if is_tuple(from), do: GenServer.reply(from, {:error, :closed})
    end)

    put_control(state, %{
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

  # --- Telemetry ---

  defp meta(state), do: %{store_key: state.store_key, agent: state.agent, backend: state.backend}

  defp session_started(state) do
    now = System.monotonic_time()

    Telemetry.execute(
      [:crowd_control, :session, :start],
      %{system_time: System.system_time(), monotonic_time: now},
      meta(state)
    )

    %{state | started_at: now}
  end

  defp session_stopped(%{started_at: nil}, _reason), do: :ok

  defp session_stopped(state, reason) do
    now = System.monotonic_time()
    measurements = %{duration: now - state.started_at, monotonic_time: now}

    if clean_exit?(reason) do
      Telemetry.execute(
        [:crowd_control, :session, :stop],
        measurements,
        Map.merge(meta(state), %{status: state.status, exit_status: state.exit_status})
      )
    else
      Telemetry.execute(
        [:crowd_control, :session, :exception],
        measurements,
        Map.merge(meta(state), %{kind: :exit, reason: reason, stacktrace: []})
      )
    end
  end

  defp clean_exit?(reason) when reason in [:normal, :shutdown], do: true
  defp clean_exit?({:shutdown, _detail}), do: true
  defp clean_exit?(_reason), do: false

  defp turn_started(state) do
    now = System.monotonic_time()

    Telemetry.execute(
      [:crowd_control, :turn, :start],
      %{system_time: System.system_time(), monotonic_time: now},
      Map.put(meta(state), :turn, state.prompt_seq)
    )

    case state.turn_span do
      nil -> %{state | turn_span: {now, 0}}
      {started, queued} -> %{state | turn_span: {started, queued + 1}}
    end
  end

  # Claude Code's `total_cost_usd` is cumulative for the process, so a turn's
  # own cost is the difference from the previous result.
  defp turn_stopped(state, {:result, subtype, map} = msg) do
    cost = Result.cost_usd(msg)

    turn_cost =
      if is_number(cost) and is_number(state.last_cost_usd) and cost >= state.last_cost_usd,
        do: cost - state.last_cost_usd,
        else: cost

    state = %{state | last_cost_usd: cost || state.last_cost_usd}

    case state.turn_span do
      nil ->
        state

      {started, queued} ->
        now = System.monotonic_time()

        error_kind =
          case Result.classify(msg) do
            {:ok, _map} -> nil
            {:error, %{kind: kind}} -> kind
          end

        # A result that answers several queued prompts closes all their spans.
        turns = Map.get(map, "turns", [map["turn"]])

        Telemetry.execute(
          [:crowd_control, :turn, :stop],
          %{duration: now - started, monotonic_time: now},
          Map.merge(meta(state), %{
            turn: map["turn"],
            turns: turns,
            cost_usd: cost,
            turn_cost_usd: turn_cost,
            usage: Result.usage(map),
            subtype: subtype,
            error_kind: error_kind
          })
        )

        %{state | turn_span: next_span(now, queued, length(turns))}
    end
  end

  defp next_span(now, queued, closed) when queued >= closed, do: {now, queued - closed}
  defp next_span(_now, _queued, _closed), do: nil

  # The audit trail for permission decisions: answers are written to stdin and
  # never reach the capture, so this event is the only record of them.
  defp decision_event(state, id, %{subtype: "can_use_tool", request: request}, reply, source) do
    Telemetry.execute(
      [:crowd_control, :control, :decision],
      %{system_time: System.system_time()},
      %{
        store_key: state.store_key,
        request_id: id,
        tool_name: request["tool_name"],
        behavior: Control.behavior(reply),
        source: source
      }
    )
  end

  # A refused SDK tool call is a permission decision the CLI never saw.
  defp decision_event(state, id, %{subtype: "mcp_message", request: request}, _reply, :gate) do
    {tool, _arguments} = SdkMcp.tool_call(request["message"])

    Telemetry.execute(
      [:crowd_control, :control, :decision],
      %{system_time: System.system_time()},
      %{
        store_key: state.store_key,
        request_id: id,
        tool_name: "mcp__#{request["server_name"]}__#{tool}",
        behavior: :deny,
        source: :gate
      }
    )
  end

  defp decision_event(_state, _id, _entry, _reply, _source), do: :ok
end
