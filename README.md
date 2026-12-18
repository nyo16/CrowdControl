# CrowdControl

[![CI on master](https://github.com/nyo16/CrowdControl/actions/workflows/ci.yml/badge.svg?branch=master&event=push)](https://github.com/nyo16/CrowdControl/actions/workflows/ci.yml?query=branch%3Amaster+event%3Apush)
[![Hex.pm](https://img.shields.io/hexpm/v/crowd_control.svg)](https://hex.pm/packages/crowd_control)
[![HexDocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/crowd_control)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](https://github.com/nyo16/CrowdControl/blob/master/LICENSE)

Orchestrate [Claude Code](https://github.com/anthropics/claude-code) and [omp](https://omp.sh/) CLI sessions in parallel from Elixir.

Run one prompt, compare models in parallel, or keep a supervised session open
for follow-up turns. Both CLIs deliver the same [session messages](docs/sessions.md#message-types).

## Run your first prompt

Use Elixir 1.19 or later (1.x), Erlang/OTP 28 or later, `make` and a C compiler
for [net_runner](https://hex.pm/packages/net_runner). Add the dependency to
`deps/0` in `mix.exs`:

```elixir
{:crowd_control, "~> 0.5.2"}
```

Install [Claude Code](https://docs.anthropic.com/en/docs/claude-code) on your
`PATH` and set `ANTHROPIC_API_KEY` in your shell. For a subscription, omp or a
self-hosted model, see [Authentication](docs/agents.md#authentication).
Run `mix deps.get`, then `iex -S mix` in your project:

```elixir
CrowdControl.run("Explain GenServer in one sentence.")
# => {:result, "success", %{"result" => "A GenServer is ...", ...}}
```

`run/2` starts and stops the CLI for you. A turn can return a non-success
result; a session failure returns `{:error, reason}`. See [Typed errors](docs/sessions.md#typed-errors).
These examples make live model calls. To try the local lifecycle without a CLI
or credentials, use the [source checkout](docs/agents.md#from-source).

## Run a fleet

Give each session its own options and send the same prompt to all of them:

```elixir
CrowdControl.run_many("Give a short example of pattern matching.", [
  [model: "sonnet"],
  [model: "haiku"]
])
```

`run_many/3` stops the sessions after collection. Results are `{pid, result}`
pairs in input order. Sessions that exit without a result can be absent.
A timeout or [budget limit](docs/sessions.md#budget-control) can return partial
results. For a different prompt per session, use [start_sessions and collect](docs/sessions.md#parallel-sessions).

## Keep a conversation open

Wait for a successful result before sending the next prompt. Unlike `run/2`,
`start_session/1` leaves cleanup to you:

```elixir
{:ok, pid} = CrowdControl.start_session(prompt: "Name one OTP behaviour.")

try do
  with [{^pid, {:result, "success", _}}] <- CrowdControl.collect([pid], 60_000),
       :ok <- CrowdControl.Session.send_prompt(pid, "When should I use it?") do
    CrowdControl.collect([pid], 60_000)
  end
after
  CrowdControl.stop_all([pid])
end
```

To process output as it arrives, [subscribe to the session](docs/sessions.md#subscribing-to-streaming-messages).

## Choose where the CLI runs

Choose the agent separately: Claude Code is the default; pass `agent: :omp`
for [omp](docs/agents.md#using-omp-oh-my-pi). Local sessions run as your OS
user. For isolation, review the [security policy](SECURITY.md) before choosing
a sandbox or granting tool permissions.

| You need | Use |
|---|---|
| A subprocess on this host | `Backend.Local` (default) |
| A container per session, without an in-container daemon | [Docker backend](docs/backends.md#docker-backend) |
| A Pod per session in an existing cluster | [Kubernetes backend](docs/backends.md#kubernetes-backend) |
| A container, Compose stack or billable GCE VM running `sandboxd` | [Sandboxd backend and providers](docs/backends.md#sandbox-providers) |

All built-in adapters ship in `:crowd_control`. Add only the optional dependencies
for the [backend or provider](docs/backends.md) you use. For example, the
[GCE provider](docs/backends.md#gce-provider) uses `:gcp_compute`.

[Running CrowdControl itself in Docker](docs/docker.md) is independent of that choice.

## Guides

- [Agents, credentials and CLI options](docs/agents.md) · [Sessions, tool approval and API reference](docs/sessions.md)
- [Backend and provider options](docs/backends.md) · [Sandbox internals](docs/sandboxes.md) · [Provider lifecycles](docs/providers.md)
- [Operations and recovery](docs/operations.md) · [Compatibility and adapter stability](docs/compatibility.md)
- [Architecture](docs/architecture.md) · [Session diagrams](docs/diagrams.md) · [Runnable examples](https://github.com/nyo16/CrowdControl/tree/master/examples)

[Security disclosures](SECURITY.md#reporting-a-vulnerability) · [Contributing](CONTRIBUTING.md) · [Apache License 2.0](https://github.com/nyo16/CrowdControl/blob/master/LICENSE)
