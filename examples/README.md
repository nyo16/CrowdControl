# CrowdControl examples

Runnable scripts demonstrating common usage patterns. Each file is a
standalone `.exs` that you can execute with:

```sh
mix run examples/<name>.exs
```

Run from the repository root with Elixir 1.19 or later in the 1.x series.
Install the project dependencies with `mix deps.get` first.

For local Claude Code examples, install `claude` on your `PATH` and set
`ANTHROPIC_API_KEY` for scripts that fetch it. The omp examples use `omp`
and its configured model provider; the mixed run in `omp_agent.exs` also
requires an authenticated `claude`. Sandbox examples have their own
prerequisites below and do not require a local agent CLI.

| Example | Demonstrates |
|---------|--------------|
| [`single_session.exs`](single_session.exs) | Basic subscribe + streaming loop for one session |
| [`parallel_models.exs`](parallel_models.exs) | Run the same prompt across sonnet / opus / haiku side-by-side |
| [`streaming.exs`](streaming.exs) | Render assistant deltas as they arrive |
| [`multi_turn.exs`](multi_turn.exs) | Multi-turn conversation against a single session |
| [`custom_mcp.exs`](custom_mcp.exs) | Wire up an MCP config and restrict tools |
| [`error_handling.exs`](error_handling.exs) | Timeouts, oversized prompts, a nonexistent executable |
| [`bounded_pool.exs`](bounded_pool.exs) | Saturate `max_sessions` and degrade gracefully |
| [`omp_agent.exs`](omp_agent.exs) | Drive [omp](https://omp.sh/) over JSON-RPC and mix it with Claude Code |
| [`omp_custom_provider.exs`](omp_custom_provider.exs) | Point omp at a self-hosted vLLM / OpenAI-compatible endpoint |
| [`sandbox_lifecycle.exs`](sandbox_lifecycle.exs) | The sandbox itself, one step at a time: FIFO, tee file, a mid-line byte-exact reattach, and a killed CLI ending the session. Needs Docker and `alpine`, no API key — see [`docs/sandboxes.md`](../docs/sandboxes.md) |
| [`sandboxd_docker.exs`](sandboxd_docker.exs) | Drive a sandbox over HTTP with `Backend.Sandboxd` + `Provider.Docker` (needs Docker and a sandboxd image) |
| [`compose_stack.exs`](compose_stack.exs) | A two-service stack: internal-only sandbox plus an egress proxy sidecar (needs Docker and a proxy image) |
| [`compose_browser_stack.exs`](compose_browser_stack.exs) | `Preset.browser_stack/1` on Compose: a sandbox with no egress drives a headless Chromium in another container, which reaches the internet only through a Smokescreen allowlist proxy; a Vector sidecar ships the redacted transcript and the proxy's decisions. Needs Docker ≥ 25.0.5 and the example images (build commands in the file). No API key by default — a Node stand-in agent drives the browser — or Claude Code with `ANTHROPIC_API_KEY` plus `CC_API_PROXY_IMAGE` |
| [`kubernetes_task.exs`](kubernetes_task.exs) | Fan out N sandboxes as concurrent tasks, one Pod each, and verify nothing leaked. Needs a cluster and `:kubereq`; no API key and no custom image — the in-Pod CLI is a `sh` loop wired in through `CrowdControl.Agent`. `CC_K8S_HOSTPATH=/tmp/ws` mounts one shared volume across the Pods, and each reports the growing line count |
| [`kubernetes_fanout.exs`](kubernetes_fanout.exs) | Batch shape: a queue of tasks with **different parameters each** (model, per-task CPU), a **max-concurrency ceiling**, and one report at the end — per-task timings, speedup, observed peak vs limit, and a leak check. `CC_K8S_HOSTPATH=/tmp/cache` adds a batch-wide shared cache and a hit/miss column |
| [`kubernetes_browser_stack.exs`](kubernetes_browser_stack.exs) | The same layout on Kubernetes: sandbox, browser and proxy Pods, each fenced by its own NetworkPolicy and found through `hostAliases` instead of DNS. `CC_K8S_CONTEXT` names the cluster; `CC_K8S_AGGREGATOR` adds a `:pod` Vector sidecar shipping to an in-cluster aggregator. Ends with a `list_live/1` leak check. Needs Kubernetes ≥ 1.30 whose CNI passes the enforcement probe (or `CC_K8S_NETWORK_PROBE=false`, see the file), `:kubereq` and the example images |
| [`gce_spot_vm.exs`](../packages/crowd_control_gce/examples/gce_spot_vm.exs) | **BILLABLE** — one GCE spot VM per sandbox, reached over an SSH tunnel. Run `mix deps.get` and the example from `packages/crowd_control_gce`, not the repository root. Needs GCP credentials |
