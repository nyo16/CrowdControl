# CrowdControl GCE

`CrowdControl.Provider.Gce` runs one Compute Engine VM per sandbox, spot by default.
It connects to `sandboxd` on the VM's loopback over an OTP SSH tunnel. Launching a
VM incurs Google Cloud charges.

## Install or migrate

In a source checkout, point your application at both projects from the same revision:

```elixir
[
  {:crowd_control, path: "../CrowdControl", override: true},
  {:crowd_control_gce, path: "../CrowdControl/packages/crowd_control_gce"}
]
```

The override uses the checkout instead of resolving the adapter's Hex requirement.
Once both packages are available on Hex, use:

```elixir
[
  {:crowd_control, "~> 0.6"},
  {:crowd_control_gce, "~> 0.1.0"}
]
```

Do not combine the adapter with CrowdControl 0.5.x: that line already defines the
provider. Replace a direct `:gcp_compute` dependency if it was only for this provider.
The adapter includes the Compute client and starts OTP `:ssh`. A core-only release
needs neither. Run `mix deps.get` and rebuild releases on **every** node that can
launch, reattach or reap GCE sessions before resuming work.

The module name, stored handle, `:crowd_control` configuration keys and telemetry
events are unchanged. Keep the same sandboxd secret, project, zone and API endpoint
when resuming existing sessions. Core can still read legacy records without loading
the adapter, but cannot reconnect to or delete VMs on its own.

## Use

Configure a stable secret and Compute credentials on each participating node. For
example, for a short-lived shell session with a Google access token:

```elixir
# config/runtime.exs
import Config

config :crowd_control,
  sandboxd_secret: System.fetch_env!("CC_SANDBOXD_SECRET"),
  gce: [
    project: System.fetch_env!("GCP_PROJECT"),
    zone: "us-central1-a",
    token_provider: {GcpCompute.TokenProvider.Static, System.fetch_env!("GCP_ACCESS_TOKEN")}
  ]
```

Use a refreshing token provider for long-lived deployments. Select the provider
in the same `:backend` option as before:

```elixir
provider = {CrowdControl.Provider.Gce,
  sandboxd_url: System.fetch_env!("CC_SANDBOXD_URL"),
  sandboxd_sha256: System.fetch_env!("CC_SANDBOXD_SHA256"),
  machine_type: "e2-standard-2",
  source_image: System.fetch_env!("GCE_AGENT_IMAGE")}

backend = {CrowdControl.Backend.Sandboxd, provider: provider}
```

Supply a compatible image with the desired CLI installed, or use `:bootstrap_script`.
The VM must be reachable over SSH and able to download the matching Linux `sandboxd`
archive. See the [provider guide](https://github.com/nyo16/CrowdControl/blob/master/docs/providers.md)
for networking, checksums and deadlines, and the
[billable example](https://github.com/nyo16/CrowdControl/blob/master/packages/crowd_control_gce/examples/gce_spot_vm.exs)
for IAM, bootstrapping and a complete call.

## Development

From `packages/crowd_control_gce`, run `mix deps.get`, `mix test` and `mix docs`.
Development and tests use the adjacent core checkout and an independent lockfile.
The default tests use a local SSH server and a Compute stub; they need no credentials.
The `:gce` test is excluded because it provisions a real VM.

`MIX_ENV=prod mix hex.build` builds a local archive with a Hex dependency on core.
It does not publish anything. The adapter has its own version and is not published by
core's release workflow.
