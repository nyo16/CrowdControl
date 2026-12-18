# Security Policy

## Supported Versions

Only the latest released minor version receives security fixes.

| Version | Supported          |
| ------- | ------------------ |
| 0.5.x   | :white_check_mark: |
| < 0.5   | :x:                |

## Reporting a Vulnerability

**Please do not open public GitHub issues for security reports.**

Email vulnerability reports to **niko@hackthebox.eu** with:

- A description of the issue and the impact
- Steps to reproduce (proof of concept where possible)
- The version of `crowd_control` affected
- Any suggested remediation

You will receive an acknowledgement within 5 business days. We aim to
release a fix within 90 days of acknowledgement and will coordinate
disclosure with you.

## Scope

In scope:

- Shell / argument / environment injection through `CrowdControl.CLI` or a
  `CrowdControl.Agent` adapter (e.g. `CrowdControl.Agent.Omp`)
  and `CrowdControl.Backend.Local` (environment handoff, `sanitize_path!/1`,
  `validate_env!/1`, `CrowdControl.Backend.Shell.escape/1`).
- Sandbox escape or credential disclosure through
  `CrowdControl.Backend.Docker` (container config, exec command
  construction, environment injection).
- Sandbox escape or credential disclosure through
  `CrowdControl.Backend.Kubernetes` (Pod manifest hardening, exec command
  construction, the env-file stdin channel, NetworkPolicy posture).
- `CrowdControl.Reaper` destroying sandboxes it does not own.
- Information disclosure through temp files, logs, or process listings.
- Denial of service against the session supervisor or individual sessions
  (resource exhaustion, hang vectors).
- Container hardening regressions in the provided `Dockerfile` and
  `docker-compose.yml`.

Out of scope:

- Vulnerabilities in the upstream `claude` / `omp` CLIs.
- Vulnerabilities in `net_runner` (report upstream).
- Issues that require the attacker to already have local code-execution
  on the host where the library runs.

## Hardening Notes

See [Authentication](docs/agents.md#authentication) for credential transport
outside argv, [Running CrowdControl in Docker](docs/docker.md) for non-root
users, dropped Linux capabilities and read-only root filesystems, and
[Backend and provider options](docs/backends.md) for per-session hardening.
Changes are recorded in the [changelog](CHANGELOG.md).

## Local subprocess environment

`CrowdControl.Backend.Local` starts the CLI from the BEAM's own environment,
and inside a `mix release` that environment describes the release: `RELEASE_*`
variables (including `RELEASE_COOKIE`), `BINDIR`, `ROOTDIR`, `EMU`,
`PROGNAME`, and `PATH` entries for the release's `bin` and `erts-*/bin`. The
backend always removes these before the CLI starts, so model-driven code can
neither read the distribution cookie nor resolve `erl` to the release's own
runtime. An explicit `:env` entry is applied after the scrub and wins.

`release_env: :inherit` turns the scrub off and passes the release's
environment through unchanged. Use it only when the CLI genuinely needs it;
any other value fails `provision/1` with
`{:invalid_option, {:release_env, value}}`. `sandboxd` applies the same scrub
to the processes it execs.

## Control protocol

With `:can_use_tool`, `:hooks`, `:sdk_mcp_servers` or `:on_control_request`
set, a Claude Code session answers the CLI's control requests from the host.
Five properties matter for an audit.

**Control requests come from a stream the sandbox can write to.** The CLI's
stdout, and on a remote backend the capture file the session reads it from,
are reachable from model-driven code, so a `control_request` line is not
proof that the CLI sent it. There is no way to authenticate the frames —
stdout can be forged on every backend — so the protection is gating and
bounding, and the rest is the callback's job:

- **Hooks and SDK tools receive sandbox-controllable input.** A
  `hook_callback`, an `mcp_message` and an `:on_control_request` request may
  be forged, and so may every argument in them. Each callback and each
  `CrowdControl.SdkMcp` tool must authorize its own arguments — check the
  order id belongs to the caller, the path is inside the workspace — as it
  would for any untrusted request. Hooks have no gate: they are notifications
  with no approval step to pair them with.
- **SDK tool calls are gated when `:can_use_tool` is set.** A `tools/call`
  runs only if the CLI would have let the model make it: either a
  `can_use_tool` allow for `mcp__<server>__<tool>` was answered earlier in the
  same turn and the call's arguments equal the `updatedInput` that allow sent
  back (each allow covers one call, and unused ones are cleared at the turn's
  result), or the tool is pre-approved, because the CLI never asks about it.
  Pre-approved means: it matches an `:allowed_tools` entry (the exact name,
  `mcp__<server>` or `mcp__<server>__*`); the permission mode is
  `bypassPermissions`, whether from `:permission_mode`, a `setMode` update in
  an allow's permission updates, or a `set_permission_mode` the CLI
  acknowledged; or an allow's `addRules` update granted a bare rule for it
  this session. Anything else is answered with the JSON-RPC error `-32001`
  `"tool call not approved"`, runs nothing, and emits a decision event with
  `source: :gate`. What the gate has learnt is persisted with the session, so
  a reattached session keeps it. Without `:can_use_tool` nothing is gated.
- **A tightening the CLI refuses leaves the gate where it was.** The gate
  follows `set_permission_mode/2` only once the CLI acknowledges the new
  mode. If the CLI answers with an error, or no answer arrives in time, the
  gate keeps its previous mode and the call returns `{:error, _}`. That error
  may be forged by anything that can write to the CLI's control channel
  inside the sandbox. A failed tightening, `bypassPermissions` to `default`
  say, therefore leaves SDK tools pre-approved: treat that session as
  untightened, and retry or stop it.
- **Pending requests are capped.** At most `:max_pending_control` (default
  64) requests wait on an answer at once. Past that, a new request is answered
  at once with an error — a deny for `can_use_tool` (decision event
  `source: :cap`), a JSON-RPC error for `mcp_message`, an error response for
  the rest — and is never persisted, so a flood of forged requests bounds
  both memory and Store writes. The first refusal in a turn is logged.

**Requests are captured; answers are not.** A `can_use_tool` request,
including its `input` (the full command or file content the model wants to
use), is CLI output and lands in the session's output capture like any other
line — a remote sandbox's tee file included. The decision is written to the
CLI's stdin and is never captured. The `[:crowd_control, :control, :decision]`
telemetry event (`behavior`, `source`, `tool_name`, `request_id`) is the only
record of who allowed or denied what; attach a handler if you need that
trail. See `CrowdControl.Telemetry`. The capture itself is only partly
trusted: while model-driven code runs under the CLI's own uid, it can write
to the CLI's output and to the capture file, so a captured line is the
sandbox's word, not the CLI's.

**Callbacks are MFA tuples, never funs.** Session options are written to
`CrowdControl.Store` so a reattached session can keep answering, and with
`Store.DETS` that means to disk. A closure cannot be persisted faithfully, so
a fun is refused at start with `ArgumentError`, and so is a fun, pid,
reference or port anywhere inside `extra_args`: persisted arguments must be
plain data. Keep secrets out of the `extra_args` for the same reason: they
are persisted with the rest of the options.

**Callbacks are at-least-once.** A request persisted but unanswered when the
host dies is dispatched again on reattach. A callback with side effects must
be idempotent by `request_id`. An in-BEAM MCP tool is re-run only when
declared `idempotent: true`.

**Inline `:mcp_config` maps are argv.** Each inline map becomes one JSON
argument to the CLI, visible to `ps` inside the sandbox and, on Kubernetes,
part of the `pods/exec` request URI, which an API server audit policy covering
`pods/exec` records even at the `Metadata` level. Keep credentials in a config
file or the environment, never in an inline map.

## Results, rate limits and spend read the same capture

Turn attribution, `:retry`, `:budget_usd` and `:idle_timeout` act on result
and `rate_limit_event` lines, which come from the same sandbox-writable
output as control requests. None of them can be authenticated either, so
each is bounded rather than trusted:

- **Turn attribution.** A result's `user_message_uuid(s)` only selects among
  this session's own prompt uuids (recomputed from the session key, never read
  back from the line), and `"turn"`/`"turns"` on the line are replaced by the
  session's own. A forged echo can mislabel which of the session's turns a
  result answers; it cannot name another session's, and a huge uuid list costs
  one pass over it.
- **`:retry`.** A forged `529` result from a turn with `num_turns: 1` makes
  `run/2` re-send the prompt, so "tool-safe" holds only for results the CLI
  wrote. A forged `rejected` rate limit can delay a re-send by at most
  `:max_delay_ms` (a whole `run_many/3` round), or stop it. Every re-send is
  bounded by `:max_retries` and emits `[:crowd_control, :retry]`.
- **`:budget_usd`.** A recorded cost only ever goes up: a negative
  `total_cost_usd` is ignored, and each session (each omp turn) keeps the
  highest value seen, so a forged cost can end a `run_many/3` fan-out early
  but not lower what the others have spent. A forged *result* can still stand
  in for a session's real one, which then goes uncounted, so the fleet cap is
  a budget for well-behaved sessions, not a bound against a hostile one. The
  CLI's own `:max_budget_usd` is the per-session ceiling a forged line cannot
  move.
- **`:idle_timeout`.** Any output byte restarts it, so a sandbox can hold it
  off by writing; it detects a hung CLI, not a hostile one. `:timeout`, which
  output does not refresh, is the bound against the sandbox.

## Remote sandbox backends

`CrowdControl.Backend.Docker` runs a CLI inside a container. Two properties
are load-bearing and are asserted by the test suite rather than assumed.

**Secrets never enter argv.** Environment variables reach the CLI through
the Docker exec API's `Env` array. They are deliberately not interpolated
into the `sh -c` command string as `export KEY=...`, which would place every
secret in the shell's argv — readable by `ps` *inside* the container, where
model-driven code runs, and retrievable afterwards from
`GET /exec/{id}/json`. As with a local launch, no credential is needed in
the command string. `test/crowd_control/backend/docker_test.exs` greps the
container's own `ps` output to enforce it.

**Prompts cross an `sh -c` boundary.** `send_prompt/2` content is written to
the container's FIFO via `printf %s <escaped> >> <fifo>`, quoted with the
same `CrowdControl.Backend.Shell.escape/1` used for local env values. There
is deliberately one escaper, not two. A test fires `$(touch /tmp/pwned)`
through a prompt and asserts the file is never created.

**Writes are size-bounded and ordered.** Each `write/2` is its own exec, and
it now waits for that exec to exit, so frames reach the FIFO in order. A frame
whose escaped script exceeds 120 KiB is refused with
`{:error, :frame_too_large}`: the frame travels in the `sh -c` argv, and Linux
caps one argv string at 128 KiB, so a larger one would fail inside the daemon
with an error that names none of this. An in-BEAM MCP response that large is
answered to the CLI as JSON-RPC
`-32603` instead. A write that does not finish within `:write_timeout`
(default 10 s) is `{:error, {:docker, :write_indeterminate}}`: the frame may or
may not have arrived. The Kubernetes backend writes frames on stdin and has no
such limit.

**The reaper only destroys what it owns.** Every container carries a
`crowd_control.owner` label (`config :crowd_control, :owner_id`, or `:owner` in
the backend config, defaulting to the node name). Listings filter on it
daemon-side, *and* the reaper re-checks the handle's owner locally before
destroying — destruction is irreversible, so it does not rest on a single
filter. A failed listing is treated as *unknown*, never as "nothing is live" —
the latter would delete every running sandbox.

The owner a session records must match the label its sandbox carries. If those
two can diverge, the reaper finds live sandboxes with no matching record and
destroys all of them as orphans.

**Sandbox containers are hardened by default.** `CapDrop: ALL`,
`no-new-privileges`, and `PidsLimit: 512` are applied unless overridden. The
PID ceiling matters independently of `:memory` and `:cpus`, neither of which
bounds process count — a fork bomb in model output would otherwise exhaust the
host. `:user` and `:readonly_rootfs` are opt-in because they break images that
expect root or write outside the tmpfs mounts; **enable both where your image
supports it.**

**Launch credentials do not belong in recovery records.** Before 0.5.2,
remote session records could contain `:oauth_token` or omp `:custom_provider`
credentials, including API keys and arbitrary header values. Upgrade, restart,
and revoke or rotate any affected credentials. The patched release omits the
entire provider spec and OAuth token from session options and built-in handle
configs. DETS scrubs existing records on open, but rewriting a record does
not erase old disk blocks, backups or snapshots. See the
[store upgrade procedure](docs/operations.md#upgrading-existing-stores)
for custom stores and handling historical copies. When upgrading from 0.5.2
or earlier, also rotate credentials supplied through loaded kubeconfigs,
GCE token providers and request headers that older records may contain.

### The Kubernetes backend

`CrowdControl.Backend.Kubernetes` runs a CLI inside a Pod over the API server.
Session-facing semantics match the Docker backend exactly. The security posture
does not, and the differences below cut in both directions.

**Secrets travel the exec stdin channel.** The Kubernetes exec API has no `env`
parameter — `pods/exec` has no such field and `kubectl exec` has no `--env` —
so the `Env` array that keeps provider keys out of argv under Docker has no
counterpart here. Instead the environment is written as a file over the exec
**stdin** channel (websocket channel 0) at `umask 077`, and the launch command
sources *and unlinks* it before the CLI starts. The bytes never enter argv,
never enter the Pod object, and therefore never reach etcd; the file is gone by
the time anything in the sandbox could read it back.

The two obvious alternatives were rejected, both for widening the blast radius
rather than narrowing it:

- **`env` in the Pod spec.** Puts the provider key in the Pod object — in etcd,
  readable by anyone with `get pods`, printed by `kubectl describe`. That trades
  an in-sandbox `ps` leak for a cluster-wide one.
- **A `Secret` plus `envFrom`.** Same etcd residency, plus `secrets` RBAC on the
  backend's identity, plus a second object left behind on a crash.

That reasoning is about the CLI's env, which a session supplies per exec. A
sidecar service's `env` is fixed at provision and read by a container the
backend never execs into, so the stdin channel cannot reach it; it takes the
Secret route instead (see the RBAC paragraph below).

**REGRESSION: there is no `PidsLimit` equivalent.** Docker sets a 512-PID
fork-bomb ceiling deliberately and separately from `Memory`, because neither
`:memory` nor `:cpus` bounds process count. Kubernetes has no Pod-spec field for
it: `podPidsLimit` is node-level kubelet configuration. A fork bomb in model
output is therefore **unbounded from anything this library can set**. An
operator who needs the ceiling must set `podPidsLimit` in the kubelet
configuration of every node these sandboxes can land on, and until that is done
should assume a sandbox can exhaust the node's PID space for every other Pod
scheduled beside it.

**REGRESSION: `noexec,nosuid` is not expressible.** Docker's `Tmpfs` option
takes mount flags. `emptyDir` does not — it mounts `rw,relatime` with no flag
control — so `/tmp` can stage and execute a binary even under
`readOnlyRootFilesystem: true`. Verified on `v1.34.8+orb1`. Enabling
`:readonly_rootfs` is still worth it, because it stops writes everywhere except
the mounted volumes, but it does not make those volumes non-executable and must
not be read as if it did. The same goes for a service's `host_config.tmpfs`:
on Kubernetes each entry becomes an in-memory `emptyDir` sized by its `size=`,
and its other options, `noexec,nosuid` included, are dropped. The browser
preset's `noexec,nosuid` `/tmp` therefore holds on Compose only.

**Two settings are requirements, not options.** Neither has a Docker analogue,
and neither is overridable:

- `automountServiceAccountToken: false`. A default Pod is handed roughly 1.1 KB
  of projected bearer token on disk, plus a reachable API server, inside a
  sandbox running untrusted model-driven code. That is a sandbox escape, not a
  hardening nicety.
- `enableServiceLinks: false`. Otherwise every Service's host and port in the
  namespace is injected into the sandbox's environment: free cluster
  reconnaissance for anything running in there.

**The shared kernel is the ceiling on all of it.** Every control above —
dropped capabilities, `allowPrivilegeEscalation: false`, a read-only rootfs, no
service-account token — narrows what the sandbox may *ask* of a kernel it still
shares with the node and every other Pod on it. They are defence in depth
against one bug class: a container escape defeats them together, because they
all assume the kernel enforcing them is intact.

`:runtime_class` is the only option in this backend that moves that ceiling. It
sets `runtimeClassName`, selecting a runtime handler — gVisor's `runsc`, which
answers syscalls in userspace, or Kata, which gives the Pod its own kernel in a
VM — so an escape has to get through that first. For untrusted model-driven
code this is the difference in kind; the rest is degree.

It is opt-in and never defaulted, because the RuntimeClass admission controller
rejects a Pod naming a class the cluster lacks (measured: `pod rejected:
RuntimeClass "gvisor" not found`), so a default would break every cluster
without it. Enabling it needs three things on the cluster, none of which this
library can create: nodes running the handler, a `RuntimeClass` object naming
it, and — because those node pools are normally tainted — `:node_selector` plus
`:tolerations` so the Pod can land there. GKE Sandbox and the SIG-Apps
[Agent Sandbox](https://github.com/kubernetes-sigs/agent-sandbox) project both
drive exactly this field.

A RuntimeClass that exists while its handler does not is admitted and never
runs. The backend reports the cluster's own words for it —
`FailedCreatePodSandBox: … RuntimeHandler "gvisor" not supported`, read from the
Pod's events, since a Pod that never started has neither logs nor a container
`waiting` message.

**Namespaces are the operator's boundary, not this library's.** The backend
never creates, labels or deletes a namespace: doing so needs cluster-scoped
RBAC, and an identity that can create namespaces can create them outside
whatever tenancy scheme you built. Per-tenant isolation is a namespace you
provision, with a `ResourceQuota`, a `LimitRange`, and the
`pod-security.kubernetes.io/enforce=restricted` label if you want the API server
independently enforcing what this backend already sets. What the library owns is
narrower and per-session: one Pod per session, one NetworkPolicy under
`:deny_all`, both deleted with the session.

**Network posture is never inferred.** There is no `NetworkMode: "none"` here —
a Pod always has cluster networking — so `:network` is explicit and mandatory in
the one case where guessing removes the boundary:

- `:deny_all` — the backend creates a deny-all `Ingress`+`Egress` NetworkPolicy
  selecting the Pod, before the Pod exists, and deletes it with the Pod.
- `{:policy, name}` — a policy the caller manages. It is fetched and
  provisioning fails if it is absent, rather than trusting the claim.
- `:unrestricted` — the Pod reaches the cluster and the internet.

Omitting `:network` while setting `:proxy_url` or `:api_url` returns
`{:error, {:k8s, :network_policy_required}}`, for the same reason the Docker
backend refuses to infer `bridge`.

**A declaration is not enforcement.** Any API server accepts a NetworkPolicy
object; only a CNI with a policy controller acts on one, and not necessarily on
every path. OrbStack's Kubernetes (1.36) is the measured example: it enforces
pod-to-pod and internet egress policy, yet a probe Pod under a deny-all policy
still reaches the API server. A backend that created the object and reported the
sandbox contained would be describing a boundary that does not exist. So
`:deny_all` runs a one-time per-cluster enforcement probe (a throwaway Pod under
a deny-all policy attempting egress) and refuses to provision with
`{:error, {:k8s, :network_policy_not_enforced}}` when egress succeeds. Set
`network_probe: false` only if you already know your CNI enforces.

**The probe's own failure mode, and why it is now a two-Pod test.** A single
blocked fetch conflates "the policy stopped it" with "it failed for some other
reason", and that direction of error is the dangerous one: a false *enforced*
ships a sandbox believing it has a boundary it does not have. This was not
hypothetical — the probe fetched `http://1.1.1.1` with a 5 s timeout, and it
reported enforcement on a cluster with no policy controller at all, because one
slow image pull was enough.

Two independent conditions must now both hold before enforcement is believed:

- the guarded container actually **ran** and exited non-zero. A Pod that never
  started — unschedulable, `ImagePullBackOff` — also reports phase `Failed`, and
  reading that as "blocked by policy" is exactly the false positive above; and
- the **same** attempt **succeeds** with no policy in place. That rules out a
  broken cluster network, an unreachable target, and a client that fails for its
  own reasons.

Anything else is `{:error, {:k8s, {:network_probe_inconclusive, reason}}}`, which
is never cached and never treated as enforcement — one flaky minute must not
become a permanent wrong answer.

The default target is a TCP connect to the API server's ClusterIP
(`$KUBERNETES_SERVICE_HOST`), which needs no DNS, no TLS and no internet: a
security decision should not depend on external reachability. `:network_probe_url`
selects an internet target for callers who specifically want *that* proven
blocked, and it is the less deterministic choice.

On a cluster that enforces nothing the guarded fetch simply succeeds, which is
conclusive on its own — so the common case still costs one Pod, not two.

**RBAC the backend needs.** In its `:namespace`, and nothing wider:

    pods            create, get, list, delete
    pods/exec       create
    pods/log        get                       # diagnostics on a failed provision
    events          list                      # diagnostics on a failed provision
    networkpolicies create, get, list, delete # create/delete under network: :deny_all
                                              # or with a placement: :separate service
    services        create, get, list, delete # :separate services, :sandbox_ports
    configmaps      create, get, list, delete # services with :files
    secrets         create, get, list, delete # services with env

`list` on `services`, `configmaps`, `secrets` and `networkpolicies` is the
reaper's orphan sweep: a session's service objects are created before its
sandbox Pod, so a crash in between leaves objects only a label selector can
find. Grant it wherever the reaper runs this backend; without it the sweep logs
a warning and deletes nothing. A ConfigMap is readable by anyone with
`get configmaps` in the namespace, so it carries no credentials. A service's
`env` goes in a per-session Secret, `cc-<session_key>-<service>-env`
(`crowd_control.role=service-secret`), which its container reads through
`secretKeyRef`: no literal value is in any Pod spec, a `:pod` sidecar's
included, nor in the sandbox Pod's `crowd_control.services` annotation. The
Secret is readable by anyone with `get secrets` in the namespace and is deleted
with the session, by the rollback of a failed provision, and by the orphan
sweep.

**Teardown keeps the sandbox isolated until it is gone.** A Pod with a drained
sidecar is deleted with a grace period and keeps running through it, and its
NetworkPolicy is what keeps it contained. So `destroy/1` waits for that Pod to
be gone (its grace plus 10 s) before deleting the policies, and the same for a
drained `:separate` service Pod and its own policy. A `:separate` service the
sandbox Pod can reach outlives the sandbox Pod, because a drained sidecar may
still be shipping to it. That means a service on `sbx`, and its Pod is deleted
only once the sandbox Pod's wait is over. Every other `:separate` Pod is
deleted alongside the sandbox Pod, and the waits overlap. Only direct reach
counts: if a service on `sbx` forwards onward, the peers it forwards to are not
held back. A Pod still there at the deadline, or one whose DELETE failed, keeps
its policy, and the orphan sweep, which counts a terminating Pod as live,
removes it later. If the sandbox Pod is not confirmed gone by its own deadline,
the `sbx` services are still deleted then, and only the sandbox's policy stays.
If the sandbox Pod's own DELETE failed and it may still be running (phase
`Running` or `Unknown`, or unreadable), it may run on indefinitely, so its
`sbx` services stay as well — their Pods, Services and NetworkPolicies, with a
warning naming them — and a later `destroy/1` (the reaper's orphan pass) or the
sweep removes them once the sandbox Pod is gone. For a Pending or finished one
they are deleted: its agent isn't running, and a Pending Pod's in-Pod sidecars,
which may already be up, only lose their peers, which fails closed — while
keeping them would leave them for good behind a Pod stuck Pending. If a Pending
one starts later, it runs without them and keeps its deny-all. Their
ConfigMaps and Secrets are deleted in every case:
a kept `:separate` Pod (`restartPolicy: Never`) keeps the env it loaded and the
last files it was given, and the sandbox's in-Pod sidecars can't restart once
their Secret is gone, which fails closed.
Every object carries
a `crowd_control.sweep_after_ms` annotation (provision time plus the session's
`:provision_timeout` plus `:orphan_margin_ms`, default a minute), and the sweep
leaves it alone until then, so an in-flight provision is never swept. The sweep
also deletes a finished (`Succeeded` or `Failed`), non-terminating sandbox Pod
under the same owner checks, a full `:provision_timeout` plus
`:orphan_margin_ms` after it finished, so a sandbox whose teardown failed
doesn't linger once nothing names it. Under
`network: :deny_all`, `<pod>-deny-all` is fetched again just before the
sandbox Pod is created, and a missing one fails the provision with
`{:k8s, {:policy_missing, name}}`.

**Externals are held to what they are for.** An `{:external, target}` service
the sandbox reaches is a hole in its deny-all. An `ip_block` must sit in
RFC 1918, CGNAT or ULA space or be at least a /24 (IPv4) or /56 (IPv6)
(`{:k8s, {:external_too_broad, {name, cidr}}}`); an external runs nothing, so
`egress: :allow` on one is `{:k8s, {:external_egress_forbidden, name}}`; and
port 53 or a selector reaching `kube-system` is kube-dns, refused unless the
target says `allow_dns: true`
(`{:k8s, {:external_dns_not_declared, {name, 53 | "kube-system"}}}`). That
check is best-effort, not a proof that the target cannot reach a resolver. It
matches namespace-selector *values* only (or, with no namespace selector, a
session namespace of `kube-system`), so it misses a selector that reaches
`kube-system` by another label and an `ip_block` that covers the DNS Pods. It
also knows port 53 only, so it misses a resolver on another port (OpenShift's
5353).

**Services run as non-root unless declared.** A service with no `user:` gets
`runAsNonRoot: true`, and a root uid (`"0"`, `"00"`, `"0:1000"`) needs
`weaken: [:user]`. Root is decided numerically here and on Compose, but a named
`user:` is refused here and trusted as written on Compose (see the Compose
section).

**One place this backend is stricter than Docker.** The sandbox container keeps
`capabilities.drop: ["ALL"]` with *nothing* added. Creating the FIFO needs
`CAP_MKNOD`, once, at startup — under `drop: ["ALL"]` plus
`allowPrivilegeEscalation: false` together, `mkfifo` fails with a misleading
`ENOENT`. Adding `MKNOD` to the sandbox would fix it in one line and is what
Docker's own default capability set does, but it would hold the capability for
the life of the session in exchange for one syscall. A short-lived init
container holds it for milliseconds and exits instead.

**A dependency puts the kubeconfig in a crash report, and we redact it.**
`kubereq` 0.4.5 establishes an exec/log websocket by having its Req adapter
answer a synthetic `101` and **cast** the real request to a connection process.
When the upgrade is then rejected — a Pod reaped mid-session answers 404, a wrong
container name 400, an unsupported subprotocol 403 — that process stops
abnormally, and OTP's crash report includes its last message: the cast, carrying
the whole `%Req.Request{}`.

That struct holds the kubeconfig. Measured against a live cluster:

- with a **certificate** kubeconfig, `:connect_options` carries
  `cert: <<48, 130, …>>` — client-certificate DER, in a ~2 KB `:error` line;
- with a **token** kubeconfig — the in-cluster ServiceAccount posture, i.e.
  production — `Req`'s `Inspect` implementation redacts the `authorization`
  header, but `options.kubeconfig.current_user["token"]` prints **in full**.

A failed upgrade is an ordinary event, so this is a credential reaching the log
on a normal day. `CrowdControl.LogRedactor` is a `:logger` primary filter,
installed at application start, that replaces the request term, the process state
and the client info with `:redacted_by_crowd_control` — and *only* for reports
that actually carry a `%Req.Request{}` or a Kubereq.Connect state, so other
libraries' crash reports pass through untouched. It never drops an event: the
reason, the process name and the stacktrace survive, because suppressing a crash
report would trade a credential leak for an invisible failure.

Verified on a live cluster: the report now reads
`Last message: :redacted_by_crowd_control`.

Opt out with `config :crowd_control, redact_logs: false` if you install your own
filter. The return path is separately bounded — see
`CrowdControl.Backend.Kubernetes.API`'s exception_reason/1, which keeps the same
material out of the error *term*.

## Mounted volumes

`:volumes` is accepted by `Backend.Docker`, `Backend.Kubernetes`,
`Provider.Docker` and `Provider.Compose` in one shape — see
`CrowdControl.Volume`. Two of its keys have very different blast radii, which
is why they are two keys and not one `:source`.

`:name` is managed storage: a Docker named volume, or a Kubernetes
PersistentVolumeClaim. The sandbox reaches exactly that volume and nothing
else, and a compromised sandbox can corrupt its contents — which matters if
another session mounts the same one, since a poisoned workspace is an
injection channel into the *next* agent that reads it.

`:host_path` is a hole into the machine: a Docker bind mount, or a Kubernetes
`hostPath`. Under `read_only: true` it is a disclosure boundary; without it, a
write boundary. **Untrusted model-driven code plus a writable host mount is
not a sandbox**, and some targets end the discussion entirely —
`/var/run/docker.sock` is root on the host, and a kubelet or containerd
directory is the node. Nothing here validates *which* path you mount, because
a blocklist of escape-equivalent paths cannot be complete; the decision is the
caller's, and it should be `:name` unless a host path is genuinely required.

What is enforced: no relative paths on either side, exactly one source per
mount, no duplicate targets, and no target that shadows `:fifo_path`,
`:tee_path`, `:env_path` or a directory containing one. That last check is not
cosmetic — mounting over the FIFO produces a sandbox that starts, blocks on a
FIFO nobody writes, and delivers nothing, which reads as a hang rather than a
configuration error. All of it is refused before any container, Pod or
NetworkPolicy is created.

Nothing is created for you. `Provider.Compose` is the exception and only for
`:name`, because a Compose stack declares its own volumes and destroys them
with the stack; everywhere else the storage must already exist, for the same
reason this library does not create Kubernetes namespaces.

## Sandbox agent transport

`CrowdControl.Backend.Sandboxd` drives a CLI over HTTP to `sandboxd`, an OTP
release running *inside* the sandbox, and `CrowdControl.Provider` owns the
substrate underneath it. It is opt-in and additive: `Backend.Docker`'s
FIFO/`tee` path is unchanged, works with any image that has `sh` and `tail`, and
is not deprecated.

**The bearer token authenticates external callers, and grants in-sandbox code
nothing it does not already have.** This is the single most important thing to
understand about the design. The token is in the agent's own environment, and
the untrusted party *is* the CLI the agent runs — it can read
`CC_SANDBOXD_TOKEN` from `/proc/self/environ` whenever it likes. The token
exists so that nothing *else* which can reach the agent's port can drive the
CLI. It is not a sandbox escape control, and treating it as one would be a
mistake.

**No agent port is ever routable.** Docker and Compose publish it on
`127.0.0.1` only; GCE binds it to the VM's loopback and reaches it through an
SSH tunnel. `HostIp: "127.0.0.1"` is sent explicitly on every port binding,
because omitting it makes Docker publish **two** bindings, IPv4 and IPv6, on
every interface — a one-word omission that turns a loopback port into a public
remote-exec endpoint.

**Nothing secret is persisted.** The token is derived, never stored:

    token = Base.url_encode64(:crypto.mac(:hmac, :sha256, secret, session_key), padding: false)

`session_key` is already in `CrowdControl.Store`, so reattach recomputes the
token with nothing at rest. `Store.secret_keys/0` lists `:sandboxd_secret` and
`:gce_config` so a stray copy in caller opts is stripped anyway, and
`Backend.Sandboxd.scrub/1` drops the endpoint **wholesale** rather than
field-by-field, so a future field on it cannot leak by omission. Persisting the
token instead would have made reattach trivial and put a live credential in
DETS; deriving it is strictly better, at one documented cost: **rotating
`:sandboxd_secret` fails reattach closed** with
`{:error, {:sandboxd, :unauthorized}}` for every sandbox started under the old
secret. That is the intended trade, and the integration suite asserts it.

**Comparison is constant-time** (`Plug.Crypto.secure_compare/2`) and `401`
responses have an empty body. A distinct message for "no header" versus "wrong
token" tells an attacker which half to work on, and a byte-wise comparison leaks
the token to anything that can time responses — which, for a loopback-published
port, is every process on the host.

**`GET /v1/health` is unauthenticated, and returns `{"ok": true}` and nothing
else.** A provider must poll it *before* any token round trip can have
succeeded, so it cannot require a credential. It therefore leaks nothing: no
exec state, no byte counts, no version, no capture path. Anything that can reach
the port learns only that something is listening.

**Environment variables arrive in a request body and are never logged.** Never a
query string, which lands in access and proxy logs. Inside the sandbox they are
written to a `0600` file in a `0700` directory and sourced by a wrapper that
`rm`s the file and `exec`s the CLI through `"$@"`, so nothing but the values
themselves ever needs quoting and no secret enters argv. `ps` works inside a
sandbox and the code running there is model-driven; the integration suite greps
the sandbox's own `ps` output to keep this honest.

**`PUT /v1/files` rejects traversal rather than normalizing it.** Both sides
check: `Backend.Sandboxd.API.safe_path/1` client-side and the agent's router
server-side. That is not redundancy — the client-side check is the only reason a
caller gets a comprehensible error, and the server-side check is the only one
that holds against a caller which is not this library. A request for
`/v1/files/../../etc/passwd` is refused with `400`; a legitimate absolute path
never needs `..` to express itself. The route exists solely so `Agent.Omp`'s
`:agent_dir` obligation is satisfiable on a remote sandbox. General workspace
push/pull remains out of scope.

### The Docker provider

**REGRESSION: `CrowdControl.Provider.Docker` does not block egress, and cannot.**
This is measured, not conceded:

> On one container, `Internal: true` and a published port are mutually
> exclusive. Publishing requires at least one *non-internal* endpoint, and
> attaching one restores full internet egress.

Confirmed six independent ways against Docker 29.4.0 — internal-only,
`NetworkMode: "none"`, two internal networks, `Internal` combined with each of
the four `gateway_mode_ipv4` values, and publish-then-disconnect. The failure is
**silent**: `create` answers `201` with `"Warnings": []` and
`HostConfig.PortBindings` echoes the request verbatim, while
`NetworkSettings.Ports` reads `{"8080/tcp": null}`. The provider therefore
treats "requested a binding, got no usable `HostPort`" as a hard error at
`acquire/1`, because the daemon will never say so.

So `:egress` is **required and never inferred**, exactly as `Backend.Docker`
requires an explicit `:network_mode`:

- `egress: :allow` — a private per-sandbox bridge with full outbound access.
  Correct when the sandbox is *meant* to reach an API, and honest about it.
- `egress: :no_nat` — the same bridge with
  `com.docker.network.bridge.enable_ip_masquerade=false`. **A weaker claim than
  it sounds.** The internet becomes unreachable only because return traffic has
  no SNAT; the Docker host, every container on every other Docker network, and
  Docker's embedded DNS all stay reachable. Packets still leave with a private
  source address, so on a network whose router knows a path back to the
  container subnet, egress is not guaranteed to fail. It is "no NAT", not
  "dropped".

A naive "DNS fails, therefore no egress" test reports the *opposite* of the
truth under `:no_nat` — embedded DNS keeps resolving public names. Egress was
verified by IP literal throughout.

If you need a strong egress block *and* a reachable agent, use the Compose
provider. It takes a second container to get both.

### The Compose provider

`CrowdControl.Backend.Docker` refuses to infer `:network_mode` because `bridge`
grants general outbound access and makes an egress proxy advisory rather than
enforcing. `CrowdControl.Provider.Compose` does not need that gate, and the
reason is structural rather than a matter of better defaults: **there is no
`bridge` for the caller to choose.** The provider creates the sandbox's network
itself, per session, and destroys it with the session. The sandbox is attached
to exactly one network, `<project>-sbx`, created with `Internal: true` — no
default route exists at all, so the internet, the Docker host, every container
on every other Docker network, and Docker's embedded DNS forwarder are
unreachable structurally, not by a missing NAT rule. A caller cannot name a
wider network, because the option to name one does not exist.

The proxy is therefore enforcing rather than advisory for this provider, and
the `bridge`-defeats-the-proxy failure mode is not reachable.

What *is* reachable, and must be stated:

**A sidecar with `egress: :allow` is the sanctioned hole.** It is attached to
`<project>-egress`, a plain NAT bridge, *in addition* to the internal network,
so it can relay the internet into the sandbox. That is precisely what an egress
proxy is for. `:egress` is required on every sidecar and has no default —
omitting it returns `{:error, {:compose, {:egress_required, name}}}`, the same
discipline as `{:docker, :network_mode_required}`. The sandbox itself can never
carry `:allow`: `{:error, {:compose, :sandbox_egress_forbidden}}`. The NAT
bridge is created only if some sidecar asks; if none does, it does not exist.

**Which hole, and where, depends on whether the stack uses per-service
networks.** Once a stack declares `:networks` or gives any service a
`networks:` membership, the sandbox may share **no** network with an
`egress: :allow` service other than the `:proxy_service`:
`{:error, {:compose, {:sandbox_shares_network_with_egress, {service, network}}}}`.
The proxy is exempt because it is the sandbox's only route to the Anthropic
API, and its contract (below) is the reason it exists. A stack using neither
keeps the older single-network `sbx` sidecar model, in which every service sits
on `sbx` and an `egress: :allow` sidecar there is the declared relay: with one
network there is nowhere else to put it, and refusing it would break every
such stack without making it safer. To opt into the strict model, declare
`:networks` and move each `:allow` service other than the proxy onto a network
the sandbox is not on — the two-tier browser layout is the sandbox on `sbx`,
the browser on `sbx` and `brw`, and the forward proxy on `brw` only.

**Every image is checked before anything is created.** An image is a
distribution reference (`[domain[:port]/]path[:tag][@digest]`, or a bare
`sha256:<64 hex>` Id), or `acquire/1` refuses with
`{:error, {:compose, {:bad_service, {name, :image}}}}` before any request. A
Kubernetes service's `image:` meets the same rule, as `{:error, {:k8s,
{:bad_service, {name, :image}}}}`. Compose then inspects every distinct image
once — the sandbox's, the forwarder's and each sidecar's
(`GET /images/{image}/json`, read-only). The
providers never pull, so an image the daemon does not have is
`{:error, {:compose, {:image_not_found, {name, image}}}}`, naming the first
service that uses it, rather than a create failure after the networks exist.

**A sidecar's image default user is part of its posture.** A sidecar with no
`user:` runs as whatever its image declares, so that inspect also reads the
image's default user. It passes only as a numeric uid in `1..2147483647`, with
a gid, if given, in `0..2147483647` (`1000`, `1000:1000`); Docker itself refuses
an id above that range, so this
refusal only comes earlier. Anything else — no `USER`, a name such as `node` or
`nginx`, or a spelling Docker still runs as uid 0 (`00`, `+0`, `:1000`) — is
refused with `{:error, {:compose, {:weakening_not_declared, {name, :user}}}}`
unless the service sets `user:` or names `:user` in `weaken:`. A name is
refused because Docker resolves it against the image's own `/etc/passwd`,
which proves nothing from outside. A sidecar checked this way is created from
the inspected image Id rather than its name, so a tag re-pointed between the
check and the create can't swap in an unchecked image. The sandbox is exempt,
as on Kubernetes, where its `runAsNonRoot` is opt-in through `:run_as_user`.

The numeric rule covers the image's **default** user only; the substrates
differ on an explicit one. On Compose an explicit `user:` is trusted as
written: a name is passed to Docker, which resolves it against the image's
`/etc/passwd`, and only `root` or a numeric uid 0 needs `weaken: [:user]`, so a
name the image maps to uid 0 runs as root undeclared. Kubernetes refuses a
named `user:` outright, `{:error, {:k8s, {:bad_user, {name, user}}}}`. Use a
numeric `user:` on a sidecar whose image you don't control.

**The capture file is the sandbox's alone.** A sidecar that reads the
transcript must mount the sandbox's capture volume (the same named volume or
host path) `read_only: true`, and no service may stage `:files` under the
capture directory; either is
`{:error, {:compose, {:capture_mount_writable, service}}}`, before any request.
A writable mount could truncate or rewrite the capture under the session's
byte offsets, and a pre-seeded capture is a forged transcript.

**The forwarder is the blast radius.** Reaching the agent from the host requires
a published port, and a published port requires a non-internal endpoint — the
constraint described under the Docker provider above. So the provider puts a
second, minimal container — `socat TCP-LISTEN:<port>,fork,reuseaddr
TCP:<sandbox-alias>:<port>` — on both the internal network and a publishing
bridge. That container is dual-homed and is the only part of the stack the host
can reach. It is always synthesized, never caller-supplied: a caller-supplied
forwarder command is exactly how a single-slot `busybox nc -e` gets back in, and
that drops connections while a session holds a chunked stream open. `socat` with
`fork,reuseaddr` was verified against a live daemon at 12 concurrent requests,
12/12 served.

Its publishing network, `<project>-pub`, is created with
`com.docker.network.bridge.enable_ip_masquerade=false`, so **the forwarder has
no internet either** (verified: TCP to `1.1.1.1:443` blocked from inside it).
That is not configurable; it is the property that keeps the stack's claim
strong. The documented limits of `enable_ip_masquerade=false` apply to the
forwarder and to nothing else in the stack: it is "no NAT", not "dropped". The
forwarder runs `socat` and no attacker-controlled code, which is why that weaker
posture is acceptable there and would not be for the sandbox.
The forwarder runs as `nobody` (`65534:65534`), whatever its image's default.
`:agent_port` may be any TCP port, `1..65535`: Docker Engine 20.10 or later
sets `net.ipv4.ip_unprivileged_port_start=0` in each container's network
namespace, so `nobody` can bind a privileged port too. Anything else is
`{:error, {:compose, {:bad_agent_port, {forwarder, port}}}}` before any request.

**Credentials.** With `:proxy_service` named, the provider mints a per-session
token, sets `ANTHROPIC_BASE_URL` to the proxy's network alias and
`ANTHROPIC_API_KEY` to that token in the sandbox's environment via
`CrowdControl.Backend.Credentials.apply_credentials/2`, and **removes** any real
`:api_key` rather than overriding it. The proxy receives `CC_SESSION_TOKEN` and
the real `ANTHROPIC_API_KEY`. A caller-supplied `:session_token` must start
with `ccst_`, the prefix log redaction matches, or `acquire/1` refuses with
`{:error, {:compose, {:bad_session_token, :prefix}}}`. A proxy declared without
`egress: :allow` is refused with
`{:error, {:compose, {:proxy_needs_egress, name}}}`, because a
proxy that cannot reach the upstream API fails inside the sandbox as if the
model's own request were at fault. With no `:proxy_service`, an `:api_key` is
passed into the sandbox environment unchanged — the honest no-proxy posture.
Neither `:api_key` nor `:session_token` survives into a Store record, and
`Store.scrub_opts/1` keeps every persisted service spec without its `env` and
`:files`, at every level of the opts, inside `backend:` and `provider:` tuples
included.

**`network: [internal: false]`** is accepted and gives the sandbox a NAT bridge
with full internet. It is the one option that discards everything above, so it
exists only as an explicit, typed-out act; it is never a default and is never
inferred.

### The GCE provider

`CrowdControl.Provider.Gce` runs a sandbox on a Compute Engine spot VM.

**Default posture: `external_ip: true`, with the agent bound to `127.0.0.1` and
reachable only through an SSH tunnel.** Port 22 is the only thing reachable, and
only from whatever firewall rule the operator has. Note that `gcp_compute`'s own
`:external_ip` default is `true`, so a provider that simply forgets this option
ships **publicly addressable sandbox VMs** — the default is stated explicitly
here for that reason, not because it is the most hardened choice.

`external_ip: false` is the hardened mode. It requires same-VPC connectivity to
reach port 22 — no pure-Elixir IAP tunnel client exists, verified, and
`gcloud compute start-iap-tunnel` is not something this library will shell out
to — plus Cloud NAT for the image and CLI fetch.

**The SSH key is per-session, ephemeral, and never touches disk.** An ed25519
keypair is generated in memory and supplied through a custom `key_cb`;
`save_accepted_host` is disabled so nothing can write `known_hosts`. It is set as
**instance-level** `metadata["ssh-keys"]`, never project-wide, because a
project-wide key would apply to every VM in the project. `gcp_compute` has no
`setMetadata` wrapper, so keys are create-time only and cannot be rotated on a
live VM: a session that loses its key destroys and reprovisions, which is the
right answer for a disposable spot VM.

**GCE metadata is readable by in-sandbox code.** Stating it plainly rather than
hiding it: anything in `metadata["cc-sandboxd-token"]` is readable from inside
the VM via the metadata server. That is acceptable for exactly the reason the
token is acceptable at all — see the top of this section — but it means metadata
must not be used for anything the CLI is not already entitled to. In particular
no secret is interpolated into the startup script body, and the `sandboxd`
release fetch verifies a **mandatory** SHA-256.

**REGRESSION vs Docker: a leaked VM bills forever.** The reaper is BEAM-side, so
if the node dies mid-`acquire/1` nothing local knows the VM exists. The backstop
is server-side and needs no BEAM: `max_run_duration` plus
`instanceTerminationAction: DELETE`, set at create time. Label-scoped
`list_live/1` sweeps handle the rest, and `list_live/1` paginates exhaustively
because a truncated page would make the reaper prune *live* sandboxes.

**GCE labels reject `.`**, so the Docker label keys cannot be reused:
`crowd_control-session` and `crowd_control-owner-hash` (a SHA-256 prefix, the
same trick `Backend.Kubernetes` uses because `nonode@nohost` is an illegal label
value) with the raw owner in metadata.

## Egress proxy contract

**No proxy ships with this library.** `CrowdControl.Backend.Docker` provides
the wiring (`:proxy_url`, `:session_token`) and this section specifies what a
conforming proxy must do. Operating one is the caller's responsibility.

When `:proxy_url` is set, the backend rewrites the container's environment:

    ANTHROPIC_BASE_URL = <proxy_url>
    ANTHROPIC_API_KEY  = <session_token>

and **removes** any real `:api_key` rather than merely overriding it. Leaving
a working provider credential inside a sandbox that is supposed to reach only
the proxy would defeat the entire isolation argument; that silent
double-injection is asserted against directly in the test suite.

A conforming proxy MUST:

1. **Inject the real key.** The sandbox never holds a provider credential.
   The proxy maps an opaque per-session token to the real key and attaches it
   server-side.
2. **Enforce a per-session budget ceiling.** Token spend is attributable to
   the session token, and requests are refused once the ceiling is hit. A
   compromised sandbox must not be able to spend without bound.
3. **Enforce a model allowlist.** Reject any model not permitted for that
   session, so a sandbox cannot escalate to a more expensive model.
4. **Audit every request.** Log session token, model, token counts, and
   timestamp for the full request set — this is the only record of what a
   sandbox did, since the sandbox itself is untrusted.

It SHOULD also rate-limit per session and expire session tokens on session
end; neither is handled by this library.

### Network mode is the boundary

`:network_mode` defaults to `"none"`, meaning a provisioned sandbox has no
network at all. **Widening it is the moment the isolation boundary gets
weaker.** To reach a proxy, attach the container to a named network that
routes *only* to that proxy:

    config = [
      image: "my-cli:latest",
      network_mode: "cc-egress",        # reaches the proxy and nothing else
      proxy_url: "http://egress-proxy.internal:8080",
      session_token: per_session_token
    ]

Never use `bridge` for this. `bridge` grants general outbound access, which
makes the proxy advisory rather than enforcing — a sandbox can simply route
around it, and every guarantee above becomes unverifiable.

**This is enforced, not just advised.** Setting `:proxy_url` or `:api_url`
without an explicit `:network_mode` returns
`{:error, {:docker, :network_mode_required}}`. The backend will not choose a
network mode on your behalf in the one scenario where choosing wrong silently
removes the boundary.

### Not handled here

Provider rate-limit and quota handling belongs with the proxy and is out of
scope for this library. So is workspace push/pull: the optional
`push_workspace/2` and `pull_artifacts/2` callbacks exist in the behaviour
but ship with no implementation.

## Forward-proxy contract

This is a **different proxy** from the one above. The egress proxy contract
(`:proxy_url` on Docker, `:proxy_service` on Compose) covers the API-credential
proxy the *CLI* talks to. A forward proxy carries a *browser's* general web
traffic in the strict two-tier layout — sandbox on `sbx`, browser on `sbx` and
`brw`, forward proxy on `brw` plus the NAT bridge — and the sandbox cannot reach
it. `CrowdControl.Preset.EgressProxy` (Smokescreen, port 4750) is the reference;
no image ships, and any other proxy in that seat MUST:

1. **Match a hostname allowlist on `CONNECT`**, without TLS interception.
2. **Deny loopback, link-local, RFC 1918, ULA, CGNAT and IPv6-embedded
   destinations *after* resolution, and dial the address it checked**, so an
   allowlisted name that resolves somewhere private — DNS rebinding, a cloud
   metadata address — is still refused. A dual-homed proxy can reach the host
   LAN through its NAT bridge, which is why its own check matters.
3. **Deny IP-literal targets** unless they are allowlisted.
4. **Allow port 443 only** (80 optionally).
5. **Log one structured line per decision** with an allow/deny field.
6. **Have a readiness probe that works without a shell**, or say it has none.

An allowlist is no stronger than its entries: with no TLS inspection, a client
that may `CONNECT allowed.cdn.example:443` can then speak to any tenant behind
that IP. Never allowlist a shared CDN or hosting suffix.

### The network layer is the boundary, not the browser's proxy setting

A proxy setting only constrains clients that choose to use it:

- **`playwright run-server` clients choose their own proxy.** The server passes
  a client's `proxy` launch option through unchanged, so an agent can launch
  Chromium with no proxy or a different one. The preset's image uses
  `launchServer` with the proxy fixed server-side, which is defence in depth,
  not the control.
- **Chromium bypasses loopback, and with it `169.254.169.254`, unless the bypass
  list says `<-loopback>`.** Playwright adds `<-loopback>` itself when a proxy is
  set and the bypass names no loopback host, which is why
  `CrowdControl.Preset.Browser` refuses `localhost`, `127.0.0.1`, `::1`,
  `<loopback>` and `<-loopback>` in `:proxy_bypass`. A raw Chrome or CDP image
  must pass `--proxy-bypass-list=<-loopback>` itself, and never `direct://`.
- **WebRTC ignores `--proxy-server`** and sends UDP on every interface by
  default. The preset's image passes
  `--force-webrtc-ip-handling-policy=disable_non_proxied_udp`, but the guarantee
  is that UDP has no route.

So egress MUST be impossible without the proxy: on Compose the browser has
`egress: :none` and only internal networks, and the sandbox may share no network
with an `egress: :allow` service
(`{:error, {:compose, {:sandbox_shares_network_with_egress, {service, network}}}}`);
on Kubernetes the browser's NetworkPolicy admits only its peers' ports and the
proxy is the only Pod with internet egress (TCP 443, private ranges excluded).

### The browser's ports have no authentication

Playwright MCP (8931) has no authentication and its README says it is not a
security boundary; the `launchServer` WebSocket (3000) is protected only by its
per-session path, a `ccpw_` token that is a capability — anyone who knows it and
can reach the port controls the browser. Both are protected by the network
alone: only parties sharing `sbx` with the browser reach them. The MCP server's
`--allowed-hosts` only rejects a request whose `Host` is not `<name>:8931`,
where `<name>` is the browser service's name (`browser` by default):
`CrowdControl.Preset.Browser` passes it as `MCP_ALLOWED_HOSTS`, which the
example image's `browser-sidecar.mjs` reads (default `browser:8931`), checks
as a comma-separated list of `host:port` values, and exits 2 on anything
malformed before Chromium starts. `--allowed-origins` and
`--blocked-origins` are **not** a boundary (upstream: they do not affect
redirects), so this library does not rely on them.

### Inside the browser container

- **Chromium runs with `--no-sandbox`.** Playwright launches it that way by
  default (`chromiumSandbox: false`), and the example image does not change
  it. The container's isolation is the boundary: the hardened service
  defaults (dropped capabilities, `no-new-privileges`), a `noexec,nosuid`
  `/tmp` on Compose (on Kubernetes it is an in-memory `emptyDir`, which mounts
  exec; see [the Kubernetes backend](#the-kubernetes-backend)), and the
  network layer above. A renderer compromise is therefore a compromise of the
  browser container.
- **The `ccpw_` token is in the MCP child's argv.** `browser-sidecar.mjs`
  starts `playwright mcp` with `--endpoint ws://127.0.0.1:3000/<token>`, so
  anything that can list processes inside the browser container can read it.
  Only the sidecar's own processes run there, and the token only guards a
  port that container already serves.
- **Versions and images are pinned.** The repository's `PLAYWRIGHT_VERSION`
  file is the single Playwright version: the root `Dockerfile`'s
  `sandbox-browser` stage reads it and refuses a disagreeing build arg, and
  the example browser image needs
  `--build-arg PLAYWRIGHT_VERSION=$(cat PLAYWRIGHT_VERSION)`. The example
  images' base images and the `CrowdControl.Preset.LogShipper` default Vector
  image are pinned by digest (`tag@sha256:…`).

### Log redaction is best-effort, and the aggregator can be spoofed

`CrowdControl.Preset.LogShipper` redacts every line before shipping it, with
gitleaks-derived filters plus CrowdControl's `ccst_` and `ccpw_` tokens, and
drops a line it cannot process rather than forwarding it unredacted. A regex list
always trails new credential formats and cannot see a secret the model encoded
or split: redaction is defence in depth, not a guarantee, and a shipped
transcript should be stored as if it may contain secrets.

Nor is a shipped line proof of origin. On Kubernetes the shipper is a `:pod`
sidecar sharing the sandbox's network namespace, and the sandbox Pod's policy
allows the aggregator, so code in the sandbox can push the aggregator anything,
including forged events that look like the shipper's (`.cc.host` is the Pod's
hostname, which the sandbox shares). On every substrate the capture itself is
written from inside the sandbox, so its content is the sandbox's word too. The
aggregator should treat its input as written by the sandbox.

### Docker Engine 25.0.5 or newer

Before Docker Engine 25.0.5 (and 26.0.0), the embedded DNS on an `Internal: true`
network forwarded queries upstream (CVE-2024-29018): a DNS exfiltration path out
of a network with no route. `CrowdControl.Provider.Compose` asks the daemon's
version once per `:docker_host` whenever per-service networks or an
`egress: :allow` sidecar are in use, and refuses an older one with
`{:error, {:version, :docker, have, {25, 0, 5}}}` before creating anything. The
sandbox's own isolation still assumes a patched daemon in every configuration.

### `:files` is configuration, never secrets

A service's `:files` are staged into the container on Compose and become a
ConfigMap on Kubernetes, readable by anyone with `get configmaps` in the
namespace; they are also never scanned. Credentials belong in `env:` on both
substrates. On Compose `env` is set on the container; on Kubernetes it goes in
the per-session Secret `cc-<session_key>-<service>-env` and reaches the
container through `secretKeyRef`, so no literal value is in a Pod spec (see
the Kubernetes backend's RBAC paragraph above). Either way `Store.scrub_opts/1`
keeps it out of the Store.
