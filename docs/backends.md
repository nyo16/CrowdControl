# Backend and provider options

Use this guide to configure where each session runs. For the design behind
the options, see [Sandboxes](sandboxes.md) and [Providers](providers.md).
For recovery configuration, see [Operations](operations.md).

## Sandbox Backends

> [Running CrowdControl in Docker](docker.md) puts *CrowdControl itself* in a
> container. The Docker backend puts *each CLI session* in its own container.
> You can use either, both, or neither.

By default a session runs the CLI as a local subprocess. A `backend` option
swaps that for something else:

```elixir
# Default — a local subprocess, exactly as before.
CrowdControl.start_session(prompt: "hi")

# Each session gets its own container.
CrowdControl.start_session(
  backend: {CrowdControl.Backend.Docker, image: "my-cli:latest"},
  prompt: "hi"
)
```

Set the turn deadline at the top level. Put HTTP timeouts in the backend or
provider tuple. With omp, a top-level `:provider` selects a model provider;
the `:provider` in the Sandboxd tuple selects the infrastructure.

For a custom backend, implement the nine required `CrowdControl.Backend`
callbacks. Implement `scrub/1` if handles can contain credentials. See the
[architecture guide](architecture.md)
for optional recovery and flow-control callbacks.

| Backend | Sandbox | Survives a VM restart? |
|---------|---------|------------------------|
| `Backend.Local` (default) | local subprocess | no — dies with the VM |
| `Backend.Docker` | container | yes — reattachable |
| `Backend.Kubernetes` | Pod, over the API server | yes — reattachable |
| `Backend.Sandboxd` | whatever its **provider** supplies — a container, a stack, or a VM | yes — reattachable |

`Backend.Sandboxd` is the odd one out: it is a transport with no substrate of
its own, and pairs with a `CrowdControl.Provider` that supplies one. If you want
a Compose stack or a cloud VM rather than a single container, that is the section
you want — see [Sandbox Providers](#sandbox-providers).

### Docker backend

Requires the optional `:req` dependency:

```elixir
{:req, "~> 0.5"}
```

```elixir
CrowdControl.start_session(
  backend: {CrowdControl.Backend.Docker,
    image: "my-cli:latest",
    network_mode: "none",
    cpus: 1.5,
    memory: 512 * 1024 * 1024,
    max_stream_bytes: 100 * 1024 * 1024
  },
  prompt: "Refactor lib/foo.ex"
)
```

| Option | Default | Notes |
|--------|---------|-------|
| `:image` | — | **Required.** Needs the CLI and `sh` on `PATH` |
| `:docker_host` | `unix:///var/run/docker.sock` | `tcp://host:port` also works |
| `:network_mode` | `"none"` | **Required** when `:proxy_url`/`:api_url` is set — see below |
| `:cpus` | unset | Fractional, e.g. `1.5` |
| `:memory` | unset | Bytes |
| `:tee_path` | `/var/log/cc/out.jsonl` | Where output is recorded |
| `:fifo_path` | `/var/run/cc.fifo` | Where prompts are written |
| `:max_stream_bytes` | `nil` (unbounded) | Destroys the sandbox past this much total output |
| `:volumes` | `[]` | Mounts — see [Mounting volumes](#mounting-volumes) |
| `:max_inflight_bytes` | 4 MiB | Reader backpressure watermark |
| `:timeout` | 30s | HTTP receive timeout |
| `:write_timeout` | 10s | How long a prompt write waits for its exec to exit; past it the write is `{:error, {:docker, :write_indeterminate}}` |
| `:proxy_url`, `:session_token` | unset | Egress proxy — see [SECURITY.md](../SECURITY.md#egress-proxy-contract) |

Hardening:

| Option | Default | Notes |
|--------|---------|-------|
| `:cap_drop` | `["ALL"]` | On by default; a CLI needs no capabilities |
| `:security_opt` | `["no-new-privileges:true"]` | On by default |
| `:pids_limit` | `512` | On by default — `:memory`/`:cpus` do **not** bound PIDs |
| `:user` | image default | Opt-in, e.g. `"1000:1000"`; recommended |
| `:readonly_rootfs` | `false` | Opt-in; `:tmpfs` keeps the fifo and tee writable |
| `:tmpfs` | `/tmp`, `/var/run`, `/var/log` (`noexec,nosuid`) | Mounts used when `:readonly_rootfs` is on |

The three capability settings default on because the sandbox runs untrusted
model-driven code and none of them breaks an ordinary CLI. `:user` and
`:readonly_rootfs` are opt-in because both genuinely break images that expect
root or write outside the tmpfs mounts — enable them where your image allows.

No custom image is required beyond having the CLI and `sh` available —
CrowdControl injects everything else it needs at provision time.

**Networking is never inferred.** Setting `:proxy_url` or `:api_url` without an
explicit `:network_mode` returns `{:error, {:docker, :network_mode_required}}`
rather than silently picking `bridge`, which would give the sandbox general
outbound access and make an egress proxy advisory rather than enforcing.

### Kubernetes backend

Requires the optional `:kubereq` dependency:

```elixir
{:kubereq, "~> 0.4.5"}
```

One Pod per session, driven over the API server. Session-facing behaviour is
indistinguishable from the Docker backend — same FIFO/tee I/O, same byte-exact
resume, same reader contract, `reattachable?/0 == true`.

```elixir
CrowdControl.start_session(
  backend: {CrowdControl.Backend.Kubernetes,
    image: "my-cli:latest",
    namespace: "sandboxes",
    network: :deny_all,
    cpus: 1.5,
    memory: 512 * 1024 * 1024
  },
  prompt: "Refactor lib/foo.ex"
)
```

| Option | Default | Notes |
|--------|---------|-------|
| `:image` | — | **Required.** Needs the CLI plus `sh`, `tail`, `tee` and `head` on `PATH` — busybox and coreutils both suffice |
| `:namespace` | kubeconfig context's namespace, else `"default"` | **Must already exist — the backend never creates one.** Creating namespaces needs cluster-scoped RBAC, which is a larger grant than running sandboxes justifies; see below |
| `:kubeconfig` | `Kubereq.Kubeconfig.Default` | A `%Kubereq.Kubeconfig{}`, a pipeline module, or `{module, opts}`. The default covers both a developer's `~/.kube/config` and an in-cluster ServiceAccount |
| `:network` | — | `:deny_all` \| `{:policy, name}` \| `:unrestricted`. **Required** when `:proxy_url`/`:api_url` is set — see below |
| `:network_probe` | `true` | `false` skips the `:deny_all` enforcement probe, for callers who already know their CNI enforces |
| `:network_probe_image` | `"busybox:1.36"` | Image the enforcement probe runs |
| `:network_probe_url` | unset | Probe *internet* egress instead of the default, which is a TCP connect to the API server's ClusterIP. The default needs no DNS and no internet, so a security decision does not depend on external reachability — see [SECURITY.md](../SECURITY.md) |
| `:cpus` | unset | Fractional, e.g. `1.5` |
| `:memory` | unset | Bytes |
| `:tee_path` | `/var/log/cc/out.jsonl` | Where output is recorded |
| `:fifo_path` | `/var/run/cc.fifo` | Where prompts are written |
| `:env_path` | `/var/run/cc.env` | Env file, written over exec stdin and unlinked before the CLI starts |
| `:volumes` | `[]` | Mounts; `:name` is a **PersistentVolumeClaim** here — see [Mounting volumes](#mounting-volumes) |
| `:timeout` | 30s | HTTP receive timeout |
| `:exec_timeout` | 15s | Wall-clock bound on every short exec |
| `:provision_timeout` | 120s | Wall-clock bound on reaching `Running` |
| `:orphan_margin_ms` | 60s | Added to `:provision_timeout` before the orphan sweep counts a session's objects as abandoned; mainly for tests |
| `:destroy_margin_ms` | 10s | How long past a drained Pod's grace `destroy/1` waits to see it gone; mainly for tests |
| `:pod_poll_ms` | 60s | Reader's idle Pod-liveness poll |
| `:max_inflight_bytes` | 4 MiB | Reader backpressure watermark |
| `:proxy_url`, `:session_token` | unset | Egress proxy — see [SECURITY.md](../SECURITY.md#egress-proxy-contract) |
| `:services` | `[]` | Sidecars, the same `CrowdControl.Service` specs Compose takes plus a **required** `placement` (`:pod`, `:separate`, `{:external, target}`); needs an explicit `:network` — see [Providers](providers.md) |
| `:sandbox_ports` | `[]` | The sandbox's own app ports a `:separate` service sharing `sbx` may reach as `sandbox:<port>` |

Hardening:

| Option | Default | Notes |
|--------|---------|-------|
| `:cap_drop` | `["ALL"]` | On by default; the sandbox container adds nothing back |
| `:allow_privilege_escalation` | `false` | On by default |
| `:run_as_user` / `:run_as_group` | image default | Opt-in; also sets `runAsNonRoot` (for a non-zero uid) and the Pod's `fsGroup`, so the `emptyDir` volumes are writable |
| `:readonly_rootfs` | `false` | Opt-in. The fifo and tee directories are `emptyDir` volumes either way (the init container has to hand the FIFO across), so this is a pure toggle: it makes them in-memory (`medium: Memory`) and adds `/tmp` |
| `:volume_sizes` | `64Mi`, `/var/run` `8Mi` | `sizeLimit` per mount path; used only under `:readonly_rootfs` |
| `:runtime_class` | unset | `runtimeClassName` — `"gvisor"`, `"kata"`. The only option here that changes **which kernel** the container talks to; see below |
| `:node_selector` | unset | Map of node labels, e.g. `%{"sandbox.gke.io/runtime" => "gvisor"}` |
| `:tolerations` | unset | Raw toleration maps, for the tainted node pools sandbox runtimes run on |

`automountServiceAccountToken: false` and `enableServiceLinks: false` are not
options — a projected API token inside a sandbox running untrusted model-driven
code is a sandbox escape, and service links map the namespace into its
environment. Two Docker hardening measures also have **no Kubernetes
equivalent**: there is no `PidsLimit` (`podPidsLimit` is node-level kubelet
config) and `emptyDir` cannot be mounted `noexec,nosuid`. Both are stated in
[SECURITY.md](../SECURITY.md#the-kubernetes-backend) rather than silently dropped;
read that before running this against untrusted output.

**Sandbox runtimes are the kernel boundary, and they are opt-in.** Everything in
the table above narrows what the container may *ask* of a kernel it still shares
with the host; one container escape defeats the lot together. A RuntimeClass
changes which kernel answers the syscall at all — gVisor's `runsc` handles them
in userspace, Kata gives the Pod its own VM:

```elixir
{CrowdControl.Backend.Kubernetes,
  image: "my-cli:latest",
  network: :deny_all,
  runtime_class: "gvisor",
  # A RuntimeClass alone is usually not enough: sandbox node pools are tainted,
  # and a Pod that cannot tolerate the taint sits Pending until
  # :provision_timeout. GKE Sandbox uses this pair.
  node_selector: %{"sandbox.gke.io/runtime" => "gvisor"},
  tolerations: [
    %{"key" => "sandbox.gke.io/runtime", "operator" => "Equal",
      "value" => "gvisor", "effect" => "NoSchedule"}
  ]}
```

It is never defaulted, because the RuntimeClass admission controller rejects a
Pod naming one the cluster does not have — measured, verbatim: `pods "cc-…" is
forbidden: pod rejected: RuntimeClass "gvisor" not found`. Guessing would turn
every cluster without gVisor into a provisioning failure. What you need on the
cluster side is a node pool running `runsc` or Kata and a matching `RuntimeClass`
object; GKE Sandbox, and the SIG-Apps
[Agent Sandbox](https://github.com/kubernetes-sigs/agent-sandbox) project, both
configure exactly this field.

If the RuntimeClass exists but the *nodes* do not implement its handler, the Pod
is admitted and never starts. That used to read as a bare
`{:k8s, :provision_timeout}`; the backend now reports the cluster's own reason —
`FailedCreatePodSandBox: … RuntimeHandler "gvisor" not supported` — because a
Pod that never started has no logs and no container `waiting` message, and the
explanation exists only in its events.

**Network posture is never inferred.** A Pod always has cluster networking —
there is no `NetworkMode: "none"` here — so `:network` is explicit, and omitting
it while setting `:proxy_url`/`:api_url` returns
`{:error, {:k8s, :network_policy_required}}`. Under `:deny_all` the backend also
*proves* the policy is enforced with a one-time per-cluster probe, and refuses
to provision with `{:error, {:k8s, :network_policy_not_enforced}}` if it is not.
Any API server accepts a NetworkPolicy object; only a CNI with a policy
controller acts on one.

Runnable examples, neither needing an API key or a custom image:

- [`examples/kubernetes_task.exs`](https://github.com/nyo16/CrowdControl/blob/master/examples/kubernetes_task.exs) — fan out N
  sandboxes as concurrent tasks, one Pod each, then ask the API server whether
  anything leaked.
- [`examples/kubernetes_fanout.exs`](https://github.com/nyo16/CrowdControl/blob/master/examples/kubernetes_fanout.exs) — the batch
  shape: a queue of tasks with different parameters each, a max-concurrency
  ceiling, and a report of every result at the end.

RBAC the backend's identity needs, in `:namespace`:

    pods            create, get, list, delete
    pods/exec       create
    pods/log        get                       # diagnostics on a failed provision
    events          list                      # diagnostics on a failed provision
    networkpolicies create, get, list, delete # under network: :deny_all, or with
                                              # a placement: :separate service
    services        create, get, list, delete # :separate services, :sandbox_ports
    configmaps      create, get, list, delete # services with :files
    secrets         create, get, list, delete # services with env

`list` on `services`, `configmaps`, `secrets` and `networkpolicies` is the
reaper's orphan sweep (`CrowdControl.Backend.Kubernetes.sweep_orphans/1`);
grant it wherever the reaper runs this backend, even before any session uses
`:services`. A service's `env` lives in a per-session Secret
(`cc-<session_key>-<service>-env`) its container reads through
`secretKeyRef`, so no literal value is in any Pod spec.

**Namespace isolation is yours to provision, deliberately.** The backend runs
every sandbox in `:namespace` and never creates, labels or deletes one: that
would need cluster-scoped `namespaces` RBAC, and a library that can create
namespaces can create them anywhere. Isolating a tenant is therefore a
namespace you make, with a `ResourceQuota` and `LimitRange` on it, plus the
`pod-security.kubernetes.io/enforce=restricted` label if you want the API
server enforcing what this backend already sets:

```bash
kubectl create namespace sandboxes
kubectl label namespace sandboxes pod-security.kubernetes.io/enforce=restricted
kubectl -n sandboxes create quota cc --hard=pods=50
```

Then pass `namespace: "sandboxes"`. Per-*session* isolation is the Pod itself —
one Pod per session, a deny-all NetworkPolicy under `:network`, and optionally a
sandbox runtime above.

Reaper configuration is the same shape as Docker's — the backend entry needs
whatever `list_live/1` requires to reach the cluster and rebuild handles:

```elixir
config :crowd_control,
  store: {CrowdControl.Store.DETS, path: "/var/lib/crowd_control/sessions.dets"},
  owner_id: "worker-1",

  reaper: [
    backends: [
      {CrowdControl.Backend.Kubernetes,
       image: "my-cli:latest", namespace: "sandboxes", network: :deny_all}
    ],
    sweep_interval: :timer.minutes(5),
    reap_grace_ms: 60_000
  ]
```

Pods are selected by a `crowd_control.owner_hash` label rather than the raw
owner, because `nonode@nohost` is not a legal label value. The raw owner rides
along in a `crowd_control.owner` annotation, so the reaper's local ownership
re-check still compares exact strings.

### Durability and reattach

A container outlives the session that created it, which is the whole reason
the rest of this machinery exists.

```elixir
config :crowd_control,
  # Where session records live. ETS (default) survives a session crash;
  # DETS also survives a node restart.
  store: {CrowdControl.Store.DETS, path: "/var/lib/crowd_control/sessions.dets"},

  # Scopes ownership. Defaults to the node name.
  owner_id: "worker-1",

  reaper: [
    backends: [{CrowdControl.Backend.Docker, image: "my-cli:latest"}],
    sweep_interval: :timer.minutes(5),
    reap_grace_ms: 60_000
  ]
```

`CrowdControl.Reaper` reconciles live containers against stored records at
boot and on a timer:

| live? | stored? | action |
|-------|---------|--------|
| yes | yes | reattach a session to it |
| yes | no | orphan — destroy it |
| no | yes | stale record — delete it |

Only `Backend.Local` writes nothing to the store: a local subprocess dies with
the VM, so there is nothing to reattach and the per-chunk write would be pure
overhead.

Two safety properties are worth knowing about, because both are load-bearing:

- A backend whose container listing **fails** is skipped, never read as
  "nothing is live". The latter would destroy every running sandbox.
- Containers are labelled with `:owner_id` and the reaper only destroys its
  own. Two nodes cannot reap each other's work.

### Mounting volumes

A sandbox is empty on purpose: the CLI, a FIFO, a tee file, nothing else.
Mounting is how a workspace, a package cache or a directory of fixtures gets
in. One shape works on every substrate — see `CrowdControl.Volume`:

```elixir
[
  volumes: [
    %{name: "workspace", target: "/workspace"},
    %{host_path: "/srv/fixtures", target: "/fixtures", read_only: true}
  ]
]
```

| Key | Meaning |
|---|---|
| `:name` | Managed storage: a Docker named volume, or a Kubernetes `PersistentVolumeClaim` |
| `:host_path` | A path on the machine running the container: a Docker bind mount, or a Kubernetes `hostPath` |
| `:target` | Absolute path inside the sandbox. **Required** |
| `:read_only` | Default `false` |

They are separate keys rather than one overloaded `:source` because they are
not the same decision, and a review can grep for one without the other.

**Nothing is created for you.** A `:name` must already exist — a Docker volume,
or a *bound* PVC. `Provider.Compose` is the one exception, because a Compose
stack declares and owns its named volumes: declare them in the stack's
top-level `:volumes` and mount them from a service's own `:volumes`.

Refused before anything is created, rather than at the API server:

- a target that is not absolute, or a relative `:host_path` — the Docker CLI
  resolves those against the shell's cwd, the Engine API and Kubernetes do not
  resolve them at all;
- both `:name` and `:host_path` on one mount;
- two mounts on the same target — Docker takes the last, Kubernetes rejects the
  Pod, so the same config would behave differently per substrate;
- a target that shadows `:fifo_path`, `:tee_path` or `:env_path`, **or a
  directory holding one**. That mount does not fail loudly: the sandbox starts,
  the CLI blocks on a FIFO nobody writes, and the reader delivers nothing.

> **A writable `:host_path` is not a sandbox.** It hands model-driven code part
> of the machine's filesystem; `/var/run/docker.sock` or a kubelet directory is
> a full escape. Prefer `:name`, and `read_only: true` when a host path is
> genuinely needed. See [SECURITY.md](../SECURITY.md).

#### Getting a real CLI to run in a sandbox

Mounting is what makes an agent's own configuration reach the sandbox, and both
CLIs need something. Measured against a container and a Pod running
`claude` 2.1.252 and `omp` 18.0.11 on a local OpenAI-compatible endpoint:

```elixir
# omp: render the provider dir on the host, mount it, name the in-sandbox path.
# It must be WRITABLE — omp opens a SQLite database inside it, and a read-only
# mount fails with "Cannot open an anonymous database in read-only mode".
dir = CrowdControl.Agent.Omp.provider_dir!(base_url: "http://…/v1", api_key: key)

CrowdControl.run("…",
  backend: {CrowdControl.Backend.Docker, image: "my-agents:latest",
            network_mode: "bridge",
            volumes: [%{host_path: dir, target: "/agent"}]},
  agent: :omp, agent_dir: "/agent",
  # :agent_dir and :custom_provider are mutually exclusive, so the key the
  # rendered models.yml refers to has to be supplied here.
  env: %{"OMP_CUSTOM_PROVIDER_KEY" => key},
  model: "vllm/…")
```

For Claude Code, mount a config directory and point `CLAUDE_CONFIG_DIR` at it —
a clean container has no cached feature flags and negotiates differently against
a non-Anthropic endpoint. **Do not pass
`permission_mode: "bypassPermissions"` in a container that runs as root:**
Claude Code refuses `--dangerously-skip-permissions` under uid 0 and exits
immediately, which surfaces as `{:error, :session_exited}`. Either drop it or
set `:user` (Docker) / `:run_as_user` (Kubernetes).

### The tee-file contract

This is the part to understand before changing anything in the Docker backend.

Each session's output is appended to a single file inside the container
(`:tee_path`), and the session persists a **byte offset** into that file plus
whatever partial line it was holding. Resuming means reading the file from that
offset and re-joining the partial line — so a session interrupted in the middle
of a JSON line resumes byte-exactly, with nothing lost and nothing duplicated.

That only holds while offsets stay valid, which is why:

- **Containers are created with `RestartPolicy: no`.** A restart truncates the
  tee file and invalidates every persisted offset.
- **The tee file is capped, never rotated.** `:max_stream_bytes` destroys the
  sandbox when output grows too large. Rotation would silently invalidate every
  offset — corrupting resume in exactly the way the offset cursor exists to
  prevent. A hard cap is the correct answer for a bounded resource.

If you are tempted to add log rotation here, this is the reason not to.

## Sandbox Providers

A **backend** moves bytes; a **provider** owns the sandbox those bytes come out
of. Every backend above pairs one transport with one substrate, so a new
substrate meant writing a new transport too — and a VM has no exec API to build
one on. `CrowdControl.Backend.Sandboxd` breaks that pairing: it speaks one HTTP
protocol to one in-sandbox agent, and `CrowdControl.Provider` supplies the
substrate, so adding a substrate is provisioning code and nothing else.

```elixir
CrowdControl.start_session(
  backend:
    {CrowdControl.Backend.Sandboxd,
     provider: {CrowdControl.Provider.Docker, image: "crowd_control/sandbox:dev", egress: :allow}},
  prompt: "Refactor lib/foo.ex"
)
```

`Backend.Docker` is not deprecated and is not going anywhere: it works with any
image that has `sh` and `tail`, while this path needs an image containing the
agent. That is the trade.

| Provider | Sandbox | Reattach | Egress blocked? |
|----------|---------|----------|-----------------|
| `Provider.Docker` | one container | yes | **no** — see below |
| `Provider.Compose` | a per-session stack | yes | yes, structurally |
| `Provider.Gce` | a Compute Engine spot VM | yes | n/a — VM-level |

All three require `:req`, and a configured secret the agent token is derived
from:

```elixir
config :crowd_control, sandboxd_secret: System.fetch_env!("CC_SANDBOXD_SECRET")
```

Use at least 32 random bytes and keep it stable across restarts. It is never
persisted and never sent anywhere; each sandbox's token is
`HMAC-SHA256(secret, session_key)`, recomputed on reattach from the session key
the store already holds. Rotating it therefore fails reattach closed for every
existing sandbox — the deliberate cost of keeping no credential at rest.

### The sandboxd agent

`sandboxd` is a small OTP release (nested Mix project in `sandboxd/`, four
dependencies) that runs inside the sandbox and exposes seven routes:

| Method | Path | Notes |
|--------|------|-------|
| `GET` | `/v1/health` | readiness; the only unauthenticated route, returns `{"ok": true}` and nothing else |
| `POST` | `/v1/exec` | `{executable, args, env}` — env in the **body**, never argv; one exec per sandbox |
| `POST` | `/v1/stdin` | `{data: base64}` |
| `GET` | `/v1/stream` | `?offset=N`, chunked, **0-indexed** |
| `GET` | `/v1/status` | `{alive, exit_status, bytes, started}`, long-polled with `?wait_ms=` |
| `PUT` | `/v1/files/*path` | raw bytes, `?mode=0600`; traversal refused |
| `POST` | `/v1/shutdown` | kills the CLI; destroying the *sandbox* is the provider's job |

For stream offsets, idle timeouts and reconnect behaviour, see the
[sandbox transport guide](sandboxes.md#the-second-transport-an-agent-inside-the-sandbox).

Build an image containing it:

```sh
# minimal, for exercising the transport
docker build --target sandbox-dev -t crowd_control/sandbox:dev .

# the full image, which also carries the agent CLI
docker build -t crowd_control:latest .
```

The release embeds its own ERTS, so it also runs on a bare VM with no Erlang
installed — that is what the GCE provider depends on. It needs `libssl3` present
(ERTS's crypto NIF links against the system OpenSSL) and reads its entire
configuration from the environment: `CC_SANDBOXD_TOKEN` (required; boot fails
without it), `CC_SANDBOXD_PORT`, `CC_SANDBOXD_BIND`, `CC_SANDBOXD_CAPTURE`.

The capture file is byte-for-byte the same artifact as the Docker backend's tee
file, so [the tee-file contract](#the-tee-file-contract) applies here unchanged
— including the reason it is capped and never rotated.

### Docker provider

```elixir
{CrowdControl.Provider.Docker,
  image: "crowd_control/sandbox:dev",
  egress: :allow,
  cpus: 1.5,
  memory: 512 * 1024 * 1024}
```

| Option | Default | Notes |
|--------|---------|-------|
| `:image` | — | **Required.** Must contain the sandboxd release |
| `:egress` | — | **Required.** `:allow` or `:no_nat`; never inferred |
| `:agent_port` | `8080` | Port the agent listens on inside the container |
| `:capture_path` | `/var/log/cc/out.jsonl` | |
| `:ready_timeout` | `30_000` | How long `acquire/1` waits for `GET /v1/health` |
| `:docker_host`, `:timeout` | as `Backend.Docker` | |
| `:agent_env` | `%{}` | Extra env for the *agent*, not the CLI |
| `:volumes` | `[]` | Mounts, `[%{name: "workspace", target: "/workspace"}]` — see [Mounting volumes](#mounting-volumes) |

Hardening options are identical to the Docker backend's and come from the same
module, so the two cannot drift.

**This provider does not block egress, and does not claim to.** On one
container, `Internal: true` and a published port are mutually exclusive:
publishing requires a non-internal endpoint, and attaching one restores full
internet access. That is measured, not assumed, and the failure is silent —
Docker answers `201` with no warning and simply discards the binding. So
`:egress` is required, exactly as `Backend.Docker` requires an explicit
`:network_mode`:

- `egress: :allow` — a private per-sandbox bridge, full outbound access.
- `egress: :no_nat` — masquerade disabled. Blocks the internet, but the Docker
  host, sibling containers and embedded DNS stay reachable. It is "no NAT", not
  "dropped" — see [SECURITY.md](../SECURITY.md#the-docker-provider).

For a structural egress block *and* a reachable agent, use the Compose
provider; it takes a second container to get both.

### Compose provider

A per-session stack over the Engine API. There is no `docker compose` CLI
dependency and there never will be one — the Engine API has no compose
endpoints, so the stack is synthesized directly.

```elixir
{CrowdControl.Provider.Compose,
  image: "crowd_control/sandbox:dev",
  services: [
    %{name: "proxy", image: "cc/egress-proxy:1.2.3", egress: :allow, port: 8080}
  ],
  proxy_service: "proxy",
  volumes: [%{name: "workspace"}]}
```

| Option | Default | Notes |
|--------|---------|-------|
| `:services` | `[]` | Sidecar specs; a spec named `:sandbox_service` *is* the sandbox |
| `:sandbox_service` | `"sandbox"` | |
| `:forwarder_service` / `:forwarder_image` | `"forwarder"` / `alpine/socat:1.8.1.3` | Always synthesized, never caller-supplied; runs as `nobody`, which Docker lets bind any `:agent_port` |
| `:network` | `[internal: true, driver: "bridge"]` | |
| `:volumes` | `[]` | Named volume **declarations**, created as `<project>-<name>` and destroyed with the stack. A service mounts one through its own `:volumes` — see [Mounting volumes](#mounting-volumes) |
| `:ready` | `%{}` | Per-service healthchecks, gating start order |
| `:project_name` | `cc-<session_key>` | |
| `:proxy_service` | unset | Sidecar holding the Anthropic credential for the CLI (the API proxy — not the browser's forward proxy) |
| `:networks` | `[]` | Extra internal networks, `[%{name: "brw"}]`; a service joins one through its own `networks:` (default `["sbx"]`) |
| `:health_timeout` | `60_000` | |

Agent and hardening options are the Docker provider's, and hardening is the
**default** for every container in the stack. A service may override it with
`host_config:`: resource keys (`:shm_size`, `:init`, `:pids_limit`, `:memory`,
`:cpus`, `:tmpfs`) freely, weakening keys (`:cap_add`, `no_new_privileges:
false`, `readonly_rootfs: false`, a root `user:`) only when also named in its
`weaken: [...]` list, and `privileged` never. Every image must be a valid
reference and present on the daemon (the providers never pull); the provider
inspects each one before creating anything. A sidecar with no `user:` whose
image's default user isn't a numeric uid in `1..2147483647` (with a gid, if
given, in `0..2147483647`; no `USER`, `root`, or a name such as `node` fails)
needs a numeric `user:` or `weaken: [:user]`, and is created from the inspected
image Id. An explicit `user:` name is trusted as written, as Docker resolves it,
so a name the image maps to uid 0 runs as root undeclared. Per-service networks and any
`egress: :allow` sidecar need Docker Engine ≥ 25.0.5 (CVE-2024-29018). See
[Providers](providers.md) for the rules.

**A browser for the agent.** `CrowdControl.Preset.browser_stack/1` returns the
strict two-tier layout — sandbox on `sbx`, a Playwright browser on `sbx` and
`brw`, an allowlist forward proxy (Smokescreen) on `brw` plus the NAT bridge —
as `{services, networks, sandbox_overrides}` for Compose or Kubernetes, and
`CrowdControl.Preset.LogShipper` adds a redacting Vector sidecar over the
capture. The network is the boundary; read
[SECURITY.md](../SECURITY.md#forward-proxy-contract) first.

The sandbox sits on an `Internal: true` network with no port bindings at all: no
default route exists, so the internet, the Docker host, sibling containers and
embedded DNS are unreachable structurally rather than by a missing NAT rule. A
synthesized `socat` forwarder is dual-homed onto a publishing bridge and is the
only part of the stack the host can reach. `:egress` is required on every
sidecar and refused on the sandbox. Services address each other by name.

### GCE provider

`CrowdControl.Provider.Gce` ships in `:crowd_control`. To use it, add the
optional Compute client to your application's dependencies:

```elixir
{:gcp_compute, "~> 0.3"}
```

```elixir
{CrowdControl.Provider.Gce,
  project: "my-project",
  zone: "us-central1-a",
  sandboxd_url: "https://github.com/.../sandboxd-linux-amd64.tar.gz",
  sandboxd_sha256: "…",
  machine_type: "e2-standard-2",
  spot: true}
```

Runnable example: [`examples/gce_spot_vm.exs`](https://github.com/nyo16/CrowdControl/blob/master/examples/gce_spot_vm.exs) — one
spot VM per sandbox, end to end. It is **billable** and guarded by an explicit
`CC_GCE_CONFIRM=yes`.

| Option | Default | Notes |
|--------|---------|-------|
| `:project`, `:zone`, `:token_provider` | — | Or a ready `%GcpCompute.Config{}` as `:gce_config` |
| `:sandboxd_url` | — | **Required.** Agent tarball, published under the `sandboxd-v*` release channel: `https://github.com/nyo16/CrowdControl/releases/download/sandboxd-v0.2.0/sandboxd-linux-amd64.tar.gz`. Any URL the VM can reach over plain HTTPS works — a GCS object or your own mirror is fine |
| `:sandboxd_sha256` | — | **Required and never skipped.** The VM fetches the tarball with no credential, so the checksum is the only thing that makes an untrusted source safe. A `.sha256` sidecar ships with every release |
| `:bootstrap_script` | unset | Shell run as root before the agent installs |
| `:machine_type`, `:source_image`, `:disk_size_gb`, `:network`, `:subnetwork`, `:tags`, `:service_account`, `:scopes` | — | Instance shape, passed through to `GcpCompute.Instance.spec/1` |
| `:metadata` | `%{}` | Extra instance metadata; the provider's own keys are merged over it |
| `:spot` | `true` | |
| `:external_ip` | `true` | The agent stays on loopback regardless — see below |
| `:max_run_duration` | `ready_timeout + session timeout + 5 min` | Server-side orphan backstop |
| `:ready_timeout` | `180_000` | Operation DONE → healthy agent. Measured requirement is **31s** with no bootstrap script (8.9s insert, 0s to RUNNING, 23.8s ssh, 7.3s health; 39.9s end to end on a spot `e2-small`). Attach to `[:crowd_control, :gce, :phase]` to measure your own image |
| `:ssh_port` | `22` | |
| `:insert_timeout`, `:delete_timeout` | `300_000` | Operation polls |
| `:agent_port`, `:capture_path` | `8080`, `/var/log/cc/out.jsonl` | As the Docker provider |
| `:host_key_fp` | unset | Pin the VM's host key |

The agent binds the VM's **loopback** and is reached through an OTP `:ssh`
local-port-forward, using a per-session ed25519 key generated in memory that
never touches disk. Port 22 is the only reachable port. `external_ip: false` is
the hardened mode and needs same-VPC connectivity plus Cloud NAT.

`max_run_duration` with `instanceTerminationAction: DELETE` is a **server-side**
backstop: the reaper runs on the BEAM, so if the node dies mid-provision nothing
local knows the VM exists, and a leaked spot VM bills forever. No service
account is attached unless you ask for one — with one, the sandboxed CLI can
mint project credentials from the metadata server.

See [SECURITY.md](../SECURITY.md#sandbox-agent-transport) for the full posture of
all three, including the regressions each carries relative to the others.
