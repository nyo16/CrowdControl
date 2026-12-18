# Sessions

Start with a [configured CLI](agents.md#authentication). `CrowdControl.run/2`
and `CrowdControl.run_many/3` manage session lifetimes for you. With
`CrowdControl.start_session/1` or `CrowdControl.start_sessions/1`, you own
cleanup, even after a timeout. See the [API reference](#api-reference) and
[message types](#message-types) below for the calls and subscriber events.

Some examples use `permission_mode: "bypassPermissions"` to run unattended.
This skips permission checks. Use it only in a trusted environment; see
[tool approval](#tool-approval-interrupts-and-in-beam-tools) for alternatives.

## Quick Start

### Single session

```elixir
result = CrowdControl.run("Explain GenServer in one sentence",
  permission_mode: "bypassPermissions"
)
# => {:result, "success", %{"result" => "GenServer is...", "total_cost_usd" => 0.003}}
```

### Parallel sessions

```elixir
# Run 5 sessions with different prompts
opts_list = Enum.map(1..5, fn i ->
  [prompt: "Write a haiku about the number #{i}", permission_mode: "bypassPermissions"]
end)

{:ok, sessions} = CrowdControl.start_sessions(opts_list)
results =
  try do
    CrowdControl.collect(sessions, 120_000)
  after
    CrowdControl.stop_all(sessions)
  end

# results is [{session_pid, {:result, "success", %{...}}}, ...]
```

### Same prompt, different models

```elixir
results = CrowdControl.run_many("What is the meaning of life?", [
  [model: "sonnet", permission_mode: "bypassPermissions"],
  [model: "opus", permission_mode: "bypassPermissions"],
  [model: "haiku", permission_mode: "bypassPermissions"]
])
```

### Multi-turn conversation

Subscribe once, then wait for the first result before asking a follow-up.
The session PID in each pattern keeps replies from other sessions separate.

```elixir
{:ok, session} = CrowdControl.start_session(
  prompt: "You are a code reviewer. Wait for code to review.",
  permission_mode: "bypassPermissions"
)

CrowdControl.Session.subscribe(session)

try do
  receive do
    {:crowd_control, ^session, {:result, "success", _}} ->
      :ok = CrowdControl.Session.send_prompt(session, "Review this: def add(a, b), do: a + b")

      receive do
        {:crowd_control, ^session, {:result, "success", %{"result" => review}}} -> IO.puts(review)
        {:crowd_control, ^session, {:result, _, _} = failure} -> failure
      after
        60_000 -> {:error, :timeout}
      end

    {:crowd_control, ^session, {:result, _, _} = failure} -> failure
  after
    60_000 -> {:error, :timeout}
  end
after
  CrowdControl.stop_all([session])
end
```

### Subscribing to streaming messages

```elixir
{:ok, session} = CrowdControl.start_session(
  prompt: "Write a short poem",
  permission_mode: "bypassPermissions",
  include_partial_messages: true
)

CrowdControl.Session.subscribe(session)

# Receive all messages as they stream
defmodule Listener do
  def loop do
    receive do
      {:crowd_control, _pid, {:system_init, %{"session_id" => sid}}} ->
        IO.puts("Session started: #{sid}")
        loop()

      {:crowd_control, _pid, {:assistant, %{"message" => msg}}} ->
        IO.puts("Assistant: #{inspect(msg["content"])}")
        loop()

      {:crowd_control, _pid, {:result, "success", %{"result" => text}}} ->
        IO.puts("Done: #{text}")

      {:crowd_control, _pid, {:exit, status}} ->
        IO.puts("Exited with status: #{status}")
    after
      30_000 -> IO.puts("Timeout")
    end
  end
end

try do
  Listener.loop()
after
  CrowdControl.stop_all([session])
end
```

## Configuring sessions

For agent selection, credentials and the full CLI option table, see [Agents and authentication](agents.md).

### Working with project directories

```elixir
# Point sessions at a specific project
CrowdControl.run("Find and fix the failing test",
  add_dir: "/path/to/my/project",
  permission_mode: "bypassPermissions",
  allowed_tools: ["Read", "Edit", "Bash"]
)

# Fan out across multiple repos
repos = [
  "/home/user/api-service",
  "/home/user/web-frontend",
  "/home/user/mobile-app"
]

opts_list = Enum.map(repos, fn repo ->
  [
    prompt: "List all TODO comments in the codebase",
    add_dir: repo,
    permission_mode: "bypassPermissions"
  ]
end)

{:ok, sessions} = CrowdControl.start_sessions(opts_list)
results =
  try do
    CrowdControl.collect(sessions)
  after
    CrowdControl.stop_all(sessions)
  end
```

### Settings and config files

```elixir
# Load a custom settings JSON file
CrowdControl.run("Fix the tests",
  settings_file: "/config/claude_settings.json",
  add_dir: "/workspace",
  permission_mode: "bypassPermissions"
)

# Inline settings as JSON string
CrowdControl.run("Audit this code",
  settings_json: ~s|{"permissions":{"allow":["Read","Bash(git:*)"],"deny":["Edit","Write"]}}|,
  add_dir: "/workspace"
)

# Load MCP server configs
CrowdControl.run("Search the GitHub repo for issues",
  mcp_config: "/config/mcp_servers.json",
  strict_mcp_config: true,
  permission_mode: "bypassPermissions"
)

# Load multiple MCP configs, or pass one inline (every server needs a "type")
CrowdControl.run("Analyze the project",
  mcp_config: [
    "/config/mcp_filesystem.json",
    %{"mcpServers" => %{"docs" => %{"type" => "http", "url" => "http://localhost:4000/mcp"}}}
  ],
  permission_mode: "bypassPermissions"
)

# Custom agents per session
CrowdControl.run_many("Review this PR", [
  [
    agents: %{
      "security" => %{
        "description" => "Security reviewer",
        "prompt" => "Focus only on security vulnerabilities and data leaks."
      }
    },
    add_dir: "/workspace"
  ],
  [
    agents: %{
      "perf" => %{
        "description" => "Performance reviewer",
        "prompt" => "Focus only on performance bottlenecks and N+1 queries."
      }
    },
    add_dir: "/workspace"
  ]
])

# Bare mode (skip hooks, LSP, plugins, auto-memory)
CrowdControl.run("Quick analysis",
  bare: true,
  settings_file: "/config/claude_settings_permissive.json",
  add_dir: "/workspace",
  permission_mode: "bypassPermissions"
)

# Control which setting sources are loaded
CrowdControl.run("Check the code",
  setting_sources: ["user", "project"],
  add_dir: "/workspace"
)

# Hermetic: none of the host's settings, MCP servers or auto-memory, so the
# same prompt behaves the same on a laptop and in CI (:project keeps user settings)
CrowdControl.run("Check the code", hermetic: :full, add_dir: "/workspace")

# Load plugins from a directory
CrowdControl.run("Process this",
  plugin_dir: "/plugins/my-plugin",
  permission_mode: "bypassPermissions"
)
```

### Budget control

```elixir
# Cap spending per session (the CLI enforces it)
CrowdControl.run_many("Refactor this module for clarity", [
  [add_dir: "/path/to/project", model: "sonnet", max_budget_usd: 0.50],
  [add_dir: "/path/to/project", model: "opus", max_budget_usd: 2.00]
])

# Cap the whole fan-out: once the sessions together have spent $5, stop them
# and return what has arrived as {:budget_exceeded, partial_results}
CrowdControl.run_many("Refactor this module for clarity", opts_list, budget_usd: 5.0)

# collect/3 does the same for sessions you own, and leaves them running
CrowdControl.collect(sessions, 600_000, budget_usd: 5.0)
```

Fleet budgets use each session's cumulative `session_cost_usd`. Claude Code
reports a running total; omp reports per-turn costs. CrowdControl keeps the
original `total_cost_usd` and checkpoints the running total, so history
eviction and reattachment don't reset it. A budget is only as accurate as
the CLI's prices, which may be wrong for a self-hosted model.

### Retrying transient API failures

```elixir
# Re-send into the same session on a 429, 529, 5xx or connection failure,
# but only from a turn that ran no tools: up to 3 times, 1 s, 2 s, 4 s
# (full jitter, capped at 30 s), or until a rejected rate limit resets
CrowdControl.run("Summarize this repo", retry: true)
CrowdControl.run("Summarize this repo", retry: [max_retries: 5, max_delay_ms: 60_000])

# In rounds: only the failed sessions are re-sent, after one shared delay
CrowdControl.run_many("Summarize this repo", opts_list, retry: true)

# Retrying a turn that ran tools is your call: an MFA, called with the result
CrowdControl.run("Summarize this repo", retry: [retry_on: {MyApp.Retry, :read_only?, []}])
```

See `CrowdControl.Retry` for the rule and the delays; each re-send emits
`[:crowd_control, :retry]`.

### Structured output

```elixir
schema = %{
  "type" => "object",
  "properties" => %{"risk" => %{"type" => "string", "enum" => ["low", "medium", "high"]}},
  "required" => ["risk"]
}

for {_pid, result} <- CrowdControl.run_many("Rate this diff's risk", opts_list) do
  case CrowdControl.Result.decode_structured(result) do
    {:ok, %{"risk" => risk}} -> risk
    # :structured_output_failed, :no_structured_output, or the turn's own error
    {:error, %CrowdControl.Error{kind: kind}} -> {:failed, kind}
  end
end
```

where every entry of `opts_list` carries `json_schema: schema` (a map, or a
JSON object string). `CrowdControl.Result.usage/1` reads a result's token
counts.

### Typed errors

`run!/2` returns the result map or raises `CrowdControl.Error`; `classify/1`
returns `{:ok, map}` or `{:error, error}` without raising, for a result you
already have:

```elixir
try do
  %{"result" => text} = CrowdControl.run!("Summarize this repo")
  text
rescue
  e in CrowdControl.Error ->
    case e.kind do
      :api_error -> {:retry, e.reason.category}   # :rate_limit, :overloaded, ...
      :max_budget_exceeded -> {:stop, e.reason.cost_usd}
      _ -> reraise e, __STACKTRACE__
    end
end

# Inside a receive loop: {:result, _, _} = result
case CrowdControl.classify(result) do
  {:ok, map} -> map["result"]
  {:error, %CrowdControl.Error{kind: kind}} -> {:failed, kind}
end
```

`CrowdControl.Error.kinds/0` lists every kind. Subscribers still receive the
untyped `{:result, subtype, map}`.

### Tool approval, interrupts and in-BEAM tools

Claude Code only (CLI 2.1.268 or newer). Callbacks are `{module, function,
extra_args}` tuples, never funs — session options are persisted, and a closure
cannot be. Each is called as `apply(module, function, [request, context | extra_args])`.

```elixir
defmodule MyApp.Approver do
  def can_use_tool(%{"tool_name" => "Bash"}, _ctx), do: :defer   # ask a human
  def can_use_tool(%{"input" => input}, _ctx), do: {:allow, input}
end

{:ok, session} =
  CrowdControl.start_session(
    prompt: "Clean up the build directory",
    can_use_tool: {MyApp.Approver, :can_use_tool, []},
    permission_timeout: 600_000
  )

CrowdControl.Session.subscribe(session)

receive do
  {:crowd_control, ^session, {:control_request, id, "can_use_tool", _request}} ->
    CrowdControl.Session.respond(session, id, {:deny, "not today"})
end

# Stop the turn in progress without killing the CLI
{:ok, _} = CrowdControl.Session.interrupt(session)
```

A deferred request is re-sent to every new subscriber until answered. Callbacks
can run more than once across a host restart, so make them idempotent by
`context.request_id`.

Tools served from the BEAM, without an MCP subprocess:

```elixir
server =
  CrowdControl.SdkMcp.tool_server("app", [
    %{
      name: "lookup_order",
      description: "Look up an order by id",
      input_schema: %{"type" => "object", "properties" => %{"id" => %{"type" => "string"}}},
      call: {MyApp.Tools, :lookup_order, []}   # returns {:ok, text} | {:error, text}
    }
  ])

CrowdControl.run("Where is order 42?", sdk_mcp_servers: %{"app" => server})
# the model sees the tool as mcp__app__lookup_order
```

Control requests arrive on a stream the sandbox can write to, so a hook's or a
tool's arguments may be forged: each must authorize its own input. With
`:can_use_tool` set, an SDK `tools/call` runs only after a matching allow in
the same turn or when the tool is pre-approved (`:allowed_tools`,
`bypassPermissions`, an `addRules` grant); anything else gets JSON-RPC
`-32001`. `:max_pending_control` (default 64) bounds requests awaiting an
answer. [Security policy](../SECURITY.md#control-protocol) has the details.

Typed helpers over `control/3`, each `{:error, :unsupported}` on omp:

```elixir
{:ok, servers} = CrowdControl.Session.mcp_status(session)      # [%{"name" => _, "status" => _, ...}]
{:ok, _} = CrowdControl.Session.mcp_toggle(session, "github", false)
{:ok, _} = CrowdControl.Session.mcp_reconnect(session, "github")  # {:error, :sdk_server} for an SDK server
{:ok, %{"canRewind" => _}} = CrowdControl.Session.rewind_files(session, 2, dry_run: true)
{:ok, _} = CrowdControl.Session.stop_task(session, task_id)
{:ok, %{"effective" => _}} = CrowdControl.Session.get_settings(session)
```

`rewind_files/3` takes a turn number (`current_turn/1` counts them): every
prompt is sent with a uuid derived from the session and its turn, so the
session can name it to the CLI.

See `CrowdControl.Session` for `:hooks`, `:on_control_request`,
`:interrupt_grace`, `set_model/2` and `set_permission_mode/2`.

### Resource limits

Use these per-session options to bound a turn, limit output buffering and
control how much history a session keeps:

```elixir
CrowdControl.start_session(
  # ceiling on a single TURN. Armed at start, re-armed by send_prompt/2 --
  # not by output, so a turn that streams for longer is still killed
  # mid-flight. Size it against the slowest turn, not the conversation.
  timeout: 300_000,
  # give up on a turn that produces no output at all for this long --
  # keep_alive heartbeats count as output. Off by default; see Session timeouts
  idle_timeout: 120_000,
  # reject prompts larger than this with {:error, :prompt_too_large}
  max_prompt_size: 1_000_000,
  # a single newline-free output line over this kills the subprocess and
  # broadcasts {:error, :line_too_large} instead of buffering unbounded.
  # Defaults to 1 MiB, matching the maxFrameBytes omp advertises.
  max_line_bytes: 1_048_576,
  # cap on messages kept for get_messages/1 (oldest dropped past the cap);
  # live subscribers still receive every message
  max_messages: 10_000
)
```

## Security

### API key protection

Per-session API keys are passed in the CLI's environment, not its process arguments.
This prevents disclosure through ordinary command listings; it does not hide the
environment from a privileged host observer. See [Authentication](agents.md#authentication).

### Session limits

The `DynamicSupervisor` enforces a maximum number of concurrent sessions (default: 50). Configure via application environment:

```elixir
# config/runtime.exs
config :crowd_control, max_sessions: 100
```

When the limit is reached, `start_session/1` returns `{:error, :max_sessions_reached}`.

### Session timeouts

Sessions can be configured with an automatic timeout to prevent runaway processes:

```elixir
# A turn gets 5 minutes to finish
CrowdControl.run("Analyze this code",
  timeout: 300_000,
  add_dir: "/workspace"
)
```

The timer is armed at start and re-armed by each `send_prompt/2` call — it is **not** refreshed by output, so a single turn that streams for longer than the timeout is killed mid-flight. Size it against the slowest turn you expect rather than the length of the conversation; long autonomous tasks against a self-hosted model routinely need more than the default. On expiry, subscribers receive `{:timeout, :session_expired}` and the session shuts down.

`:idle_timeout` is the complement: it catches a turn that has gone silent — a hung CLI, a dead connection — long before the turn deadline, and any output, `keep_alive` heartbeats included, restarts it. It runs only while a prompt awaits its result, stops while a permission request waits on an answer, and fires like the deadline (an `interrupt` first when `:interrupt_grace` allows one, then destroy), broadcasting `{:timeout, :idle_expired}`. A tool that legitimately runs silent for minutes (a build, a test suite) needs a value above its runtime.

### Input validation

- `send_prompt/2` rejects non-string prompts with `{:error, :invalid_prompt}`
- Optional `:max_prompt_size` (bytes) returns `{:error, :prompt_too_large}` when exceeded

### Docker security

See [Running CrowdControl in Docker](docker.md) for container hardening details (non-root user, capability dropping, read-only filesystem, resource limits).

## API Reference

### CrowdControl (orchestration)

| Function | Description |
|----------|-------------|
| `run(prompt, opts)` | Single-shot: start session, send prompt, collect result, stop; `retry:` re-sends transient API failures |
| `run!(prompt, opts)` | As `run/2`, returning the result map or raising `CrowdControl.Error` |
| `classify(result)` | `{:ok, map}` or `{:error, %CrowdControl.Error{}}` for a `{:result, subtype, map}` |
| `run_many(prompt, opts_list, opts)` | Same prompt across N sessions with different options; `retry:` and `budget_usd:` in `opts` |
| `start_session(opts)` | Start one supervised session (returns `{:error, :max_sessions_reached}` at limit) |
| `start_sessions(opts_list)` | Start N sessions in parallel |
| `broadcast(sessions, prompt)` | Send the same prompt to all sessions |
| `collect(sessions, timeout, opts)` | Wait for result messages from all sessions; `budget_usd:` stops waiting at a spend cap |
| `stop_all(sessions)` | Gracefully stop all sessions |
| `healthy?()` | Returns `true` if the session supervisor is alive |

### CrowdControl.Session (per-instance)

| Function | Description |
|----------|-------------|
| `send_prompt(session, prompt)` | Send a user prompt |
| `subscribe(session)` | Receive messages as `{:crowd_control, pid, msg}` |
| `get_status(session)` | Returns `:starting`, `:running`, `:completed`, or `:error` |
| `get_session_id(session)` | CLI-assigned session ID |
| `get_messages(session)` | Retained messages in order, up to `:max_messages` |
| `current_turn(session)` | Turn currently in flight (prompts written so far) |
| `respond(session, request_id, decision)` | Answer a deferred control request |
| `interrupt(session)` | End the turn in progress without killing the CLI |
| `set_model(session, model)` / `set_permission_mode(session, mode)` | Change them for later turns |
| `mcp_status/1`, `mcp_toggle/3`, `mcp_reconnect/2` | List, enable/disable, reconnect the CLI's MCP servers |
| `rewind_files(session, turn, dry_run: bool)` | Restore files changed since a turn's prompt |
| `stop_task(session, task_id)` / `get_settings(session)` | Stop a background task / read the CLI's settings |
| `control(session, request, timeout)` | Send any control request (default timeout 60 s) |
| `pending_requests(session)` | Control requests still awaiting an answer |
| `stop(session)` | Graceful shutdown |

### CrowdControl.Preset (service specs)

Each returns plain service maps for Compose's or Kubernetes' `:services`, and
raises `ArgumentError` on a bad option.

| Function | Description |
|----------|-------------|
| `Preset.browser_stack(opts)` | Browser + forward proxy, wired: `{services, networks, sandbox_overrides}` for `substrate: :compose \| :kubernetes` |
| `Preset.Browser.spec(opts)` | Chromium behind Playwright `launchServer` (3000) and `playwright mcp` (8931) |
| `Preset.EgressProxy.spec(opts)` | Smokescreen hostname-allowlist forward proxy on 4750, the only `egress: :allow` service |
| `Preset.LogShipper.spec(opts)` / `services(opts)` | Vector sidecar that tails, redacts and ships the capture |

### Message types

Subscribers receive `{:crowd_control, session_pid, message}` where message is
the same shape for every agent adapter:

| Message | When |
|---------|------|
| `{:system_init, map}` | CLI initialized, contains `session_id`, `tools`, `model` |
| `{:assistant, map}` | Assistant response with `content` blocks |
| `{:user, map}` | Tool execution results |
| `{:result, subtype, map}` | Turn complete. Subtype: `"success"`, `"error_max_turns"`, `"error_max_budget_usd"`, `"error_max_structured_output_retries"`, `"error_during_execution"` (Claude Code), `"error_prompt_failed"` (omp). `map["turn"]` is the 1-based turn the result answers (Claude Code echoes each prompt's uuid, so a late result keeps its own turn); `map["turns"]` lists every prompt a result answered when Claude Code coalesced queued prompts; omp adds `map["local_only"]` for slash commands answered without a model call |
| `{:stream_event, map}` | Partial message delta (Claude Code: requires `:include_partial_messages`; omp: always) |
| `{:rate_limit, map}` | Claude Code's `rate_limit_event`; `CrowdControl.RateLimit.from_event/1` types it |
| `{:timeout, :session_expired}` | The turn deadline (`:timeout`) passed |
| `{:timeout, :idle_expired}` | The turn produced no output for `:idle_timeout` |
| `{:exit, status}` | CLI process exited with OS status code |
| `{:control_request, id, subtype, request}` | A control callback deferred; answer with `respond/3` (re-sent on every `subscribe/1`) |
| `{:control_cancelled, id}` | The CLI withdrew a pending control request |
| `{:error, {:cli_version, have, need}}` | Claude Code is older than `CrowdControl.CLI.min_version/0`; the session stops |
| `{:error, :line_too_large}` / `{:error, :stream_too_large}` | An output line passed `:max_line_bytes`, or total output passed `:max_stream_bytes`; the session stops |
| `{:error, {:write_failed, reason}}` | A prompt or control answer could not be written to the CLI |
| `{:unknown, map}` | A frame the adapter does not recognise, passed through as decoded |
