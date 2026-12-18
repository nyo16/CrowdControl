# Compatibility and adapter stability

CrowdControl is on the 0.5 release line. A `/v1` URL identifies the sandbox
HTTP protocol, not a 1.0 release of the Elixir library. The criteria below are
what a 1.0 compatibility commitment would require, not a promise that every
combination of library, adapter, CLI and daemon works today.

## Choosing versions today

- For the current patch line use `{:crowd_control, "~> 0.5.2"}`. Keep the
  application's lockfile. Before changing minor versions, read the
  [changelog](../CHANGELOG.md) and the [store upgrade instructions](operations.md#upgrading-existing-stores).
  The [security support policy](../SECURITY.md#supported-versions) is separate.
- Pin the CLI or sandbox image as well as the library. An agent adapter speaks
  a particular protocol, not every CLI with a similar name. Check Claude Code
  with the [CLI contract task](operations.md#cli-contract-check); for omp,
  exercise the [RPC adapter](agents.md#using-omp-oh-my-pi) with the model
  provider you intend to use. The Claude Code check does not test omp.
- Pick [backend and provider options](backends.md) for the environment you
  actually deploy. All built-in adapters ship in `:crowd_control`.
  Docker and Sandboxd use `:req`, Kubernetes uses `:kubereq`, and GCE also
  needs `:gcp_compute`. A local subprocess needs none of those optional Hex
  dependencies. The `sandboxd` release runs **inside** the sandbox; upgrading
  the client library does not upgrade an existing sandbox.

## What would need to stay compatible for 1.0?

### Application API

An application written against the [orchestration and session API](sessions.md#api-reference)
should keep working across compatible upgrades. That includes documented
keyword options and defaults, return and error shapes, the subscriber envelope
`{:crowd_control, pid, message}`, turn attribution, ordering, and the meaning
of partial results and timeouts. Test those behaviours from a consumer project,
including one without optional dependencies. A breaking change needs a migration
path, not just a new example.

Match the [documented messages](sessions.md#message-types) and the map keys you
use, not the entire CLI payload. Additional upstream fields are not a new
message contract. Internal GenServer state, supervisor child names and the HTTP
helpers used by individual backends are not application interfaces.

### Adapter and store behaviours

An existing implementation should compile and run against a compatible core
without editing its callback list. Use the behaviour modules as the extension
points:

| Behaviour | Contract to exercise |
|---|---|
| `CrowdControl.Agent` | Build the command, frame initialization and prompts, and decode output into session messages. |
| `CrowdControl.Backend` | Provision and run a CLI, deliver bytes and end-of-stream, write input, report liveness and exit, enumerate, reattach and destroy. |
| `CrowdControl.Provider` | Acquire a ready sandbox, rebuild a live endpoint from its handle, enumerate and release resources. |
| `CrowdControl.Store` | Round-trip, enumerate and delete records by session key. |

Adding a required callback, changing its arguments or changing what a successful
return means breaks an adapter. A new optional capability needs defined behaviour
when absent and tests with both an old and a new implementation. Account for
[runtime capability checks](architecture.md#resolution-and-probing) as well as
callbacks declared in behaviours. A handle is opaque to the application but
must remain readable by the adapter that owns it.

### Recovery across upgrades

Exercise old records with the new reader, not just a write and read by the same
version. Include a record without turn state and one stopped halfway through an
output line. Preserve the owner, session key, adapter identity, handle, byte
offset and partial buffer together. The new reader must recognize the same
sandbox, resume the correct stream and avoid sending the prompt again. A format
that cannot be read directly needs an explicit migration before deployment.

When testing a restart, use a durable store and keep the same owner and
inventory. Make the adapter modules and required runtime configuration available
**before** recovery runs. See [Reattach across a node restart](operations.md#reattach-across-a-node-restart)
for the prerequisites. Reattaching a live sandbox is different from asking the
CLI to resume a conversation by ID.

### Client and daemon

Test a new client against the oldest supported `sandboxd` release as well as the
current one. For rolling upgrades, test the reverse pairing too, or document
which side must move first. Exercise the [seven HTTP routes](backends.md#the-sandboxd-agent)
with a real client and daemon: health without credentials, bearer authentication
elsewhere, one execution per sandbox, binary stdin, file modes, status and
shutdown. A stream can end while the CLI is still alive. Verify that status and
the zero-based byte offset let the client resume without gaps or duplicates.
Changing those semantics breaks the protocol even if the JSON still decodes.
