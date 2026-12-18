# Contributing to CrowdControl

Thanks for considering a contribution!

## Development setup

```sh
# Elixir 1.20 + OTP 29 is what CI runs (mise / asdf both work); the minimum is
# Elixir 1.19, which mix.exs requires and CI tests on OTP 28
mise install elixir@1.20.2 erlang@29.0.3
# or:  asdf install elixir 1.20.2 && asdf install erlang 29.0.3

mix deps.get
mix compile
```

## Before opening a PR

Run the same checks CI runs:

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix credo --strict
mix dialyzer
mix sobelow --exit --skip
mix hex.audit
mix deps.audit
mix test
mix coveralls.html      # open cover/excoveralls.html
mix docs                # open doc/index.html
mix crowd_control.contract   # needs a `claude` binary on PATH (or CC_CONTRACT_BIN); no API key
```

CI also compiles the package as a consumer with none of the optional
dependencies (`:req`, `:kubereq`, `:telemetry`) and fails on any warning.
The GCE adapter and `sandboxd` are separate Mix projects. From the repository root:

```sh
(cd sandboxd && mix deps.get && mix compile --warnings-as-errors && mix format --check-formatted && mix test)
(cd packages/crowd_control_gce && mix deps.get && mix compile --warnings-as-errors && mix format --check-formatted && mix test)
```

Tests that need a live substrate are tagged `:docker`, `:k8s`, `:omp`,
`:sandboxd`, `:compose` and `:vector`, and are excluded by default (see
`test/test_helper.exs`). The adapter's `:gce` test is also excluded by default
and **billable** (it creates a real spot VM):

```sh
mix test --include docker
```

### Reproduce the local lifecycle and throughput checks

From the repository root, run `mix test test/smoke --trace`. This uses local
subprocess fixtures: no model credentials, Docker daemon or cloud account.
The tests exercise batch rollback, repeated starts and stops, subscriber churn
and a stream larger than the history window. The stream timing includes process
startup and JSON decoding; compare the same workload on the same host, not
against a universal messages-per-second target.

For a longer run, `CC_SOAK_WAVES=60 MIX_ENV=test mix run test/smoke/resource_soak.exs`
starts a dedicated VM. Wave zero warms caches. Each wave completes one turn,
expires one session and kills another; it fails on a surviving owned CLI, reader,
temp entry, store record or occupied slot. It reports successful-turn latency,
open descriptors (`/proc` on Linux, `lsof` on macOS) and total BEAM memory.
Compare trends after warm-up; allocator fluctuations alone are not evidence of a leak.

For live coverage, `mix crowd_control.contract` checks Claude’s flags and frames
without sending a prompt. `mix test --only omp test/crowd_control/agent/omp_provider_integration_test.exs`
uses a real omp binary and a loopback model endpoint. Run Docker and Kubernetes
tests only against disposable local infrastructure: some Kubernetes tests sweep
residue from previous runs. A passing local run is not evidence of cloud cleanup.

## Security-sensitive changes

Anything touching one of these requires extra care and a test that
exercises the adversarial input:

- `CrowdControl.CLI.sanitize_path!/1`
- `CrowdControl.CLI.build_env/1` / `validate_env!/1`
- `CrowdControl.Backend.Shell.escape/1` — the shared escaper for shell command construction.
- `CrowdControl.Backend.Local`'s environment handoff — do not expose secrets in argv.
- `CrowdControl.Backend.Docker`'s exec construction — secrets go in the exec
  API's `Env` array and must never be interpolated into the command string
- `CrowdControl.Protocol.decode_line/1`
- `CrowdControl.Reaper`'s fail-open reconciliation — a failed container listing
  must never be treated as "nothing is live"

See `test/crowd_control/security_test.exs` for the existing adversarial
test surface and extend it for any new attack vector you touch.

If you believe you have found a vulnerability, please follow
[`SECURITY.md`](SECURITY.md) instead of opening a public issue or PR.

## Commit style

- One logical change per commit.
- Imperative subject (`Add foo`, not `Added foo`).
- Body explains *why*; the diff already says *what*.
- Sign commits when possible (`git config commit.gpgsign true`).

## PR checklist

- [ ] `mix format` clean
- [ ] CI is green (compile, optional-deps consumer, format, credo, test, dialyzer, sobelow, audit, coverage, docs, CLI contract, sandboxd)
- [ ] CHANGELOG.md updated under `## Unreleased`
- [ ] New public functions have `@doc` and `@spec`
- [ ] Security-sensitive changes have adversarial tests

## Releasing

Two independent channels. Pushing the wrong tag publishes the wrong thing, so the
distinction is worth reading once.

**`v*` — the Hex package.** Sets the version from the tag, publishes to Hex, and
*also* attaches the agent tarballs to the GitHub release. The publish job runs in
the `hex` environment, which holds `HEX_API_KEY`, admits `v*` tags only, and
waits for a required reviewer: approve the pending deployment on the workflow
run once every other job is green. The tag must be a semantic version, and
`CHANGELOG.md` must already have a `## <version>` heading for it (rename
`## Unreleased` before tagging), or the job refuses to publish.

```bash
git tag v0.5.1 && git push origin v0.5.1
```

**`sandboxd-v*` — the agent tarball only.** Builds
`sandboxd-linux-{amd64,arm64}.tar.gz` plus a `.sha256` sidecar inside the target
image (an OTP release must be built on the glibc it will run on), smoke-tests that
the amd64 one actually boots and answers `GET /v1/health`, and attaches all four
files to the GitHub release. **No Hex publish** — `refs/tags/sandboxd-v…` does not
match the `refs/tags/v` gate.

```bash
git tag sandboxd-v0.1.0 && git push origin sandboxd-v0.1.0
```

Use this channel when the agent changes but the package has not, and when you
need a URL to hand to `:sandboxd_url` — which `CrowdControl.Provider.Gce`
requires, along with `:sandboxd_sha256`, because the VM fetches it over plain
HTTPS with no credential and the checksum is the only thing making that safe.

The tarballs are also uploaded as workflow artifacts on every run, including pull
requests, so you can test a change without tagging anything.
