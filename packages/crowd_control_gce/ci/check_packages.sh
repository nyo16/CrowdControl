#!/usr/bin/env bash
# Exercise the archives a consumer will actually install, never a published version.
set -euo pipefail
cd "$(dirname "$0")/.."
export MIX_ENV=prod
mkdir -p _build
stage=$(mktemp -d "$PWD/_build/packages.XXXXXX")
trap 'rm -rf "$stage"' EXIT

mix hex.build --unpack --output "$stage/adapter"
(cd ../.. && mix hex.build --unpack --output "$stage/core")

# A path override below lets us test before publication, but would hide a
# missing or incompatible Hex dependency in the adapter archive.
elixir -e '
  [path] = System.argv()
  {:ok, metadata} = :file.consult(path)
  deps = Map.new(Map.fetch!(Map.new(metadata), "requirements"), fn dep ->
    fields = Map.new(dep)
    {fields["app"], fields}
  end)
  %{"optional" => false, "requirement" => core} = Map.fetch!(deps, "crowd_control")
  false = Version.match?("0.5.2", core)
  %{"optional" => false} = Map.fetch!(deps, "gcp_compute")
' "$stage/adapter/hex_metadata.config"

# Reuse only the locked dependency sources. Separate consumer projects have
# independent build paths, so core cannot see any adapter beams or OTP apps.
export MIX_DEPS_PATH="$PWD/deps"
for consumer in local gce; do
  mkdir "$stage/$consumer"
  cp mix.lock "$stage/$consumer/"
  (
    cd "$stage/$consumer"
    cat > mix.exs <<'EOF'
defmodule Consumer.MixProject do
  use Mix.Project

  def project do
    core = {:crowd_control, path: "../core", override: true}

    deps =
      case System.fetch_env!("CONSUMER") do
        "local" -> [core]
        "gce" -> [core, {:crowd_control_gce, path: "../adapter"}]
      end

    [app: :consumer, version: "0.1.0", deps: deps]
  end
end
EOF
    export CONSUMER="$consumer"
    mix compile --warnings-as-errors
    mix release
    _build/prod/rel/consumer/bin/consumer eval '
      {:ok, _} = Application.ensure_all_started(:consumer)
      <<_::binary-size(32)>> = CrowdControl.Store.new_key()
      case System.fetch_env!("CONSUMER") do
        "local" ->
          false = Code.ensure_loaded?(CrowdControl.Provider.Gce)
          for app <- [:ssh, :gcp_compute, :req, :kubereq, :telemetry] do
            {:error, :bad_name} = :code.lib_dir(app)
          end
        "gce" ->
          true = List.keymember?(Application.started_applications(), :ssh, 0)
          Application.put_env(:crowd_control, :sandboxd_secret, :crypto.strong_rand_bytes(32))
          key = CrowdControl.Provider.Gce.Tunnel.metadata_ssh_keys("session")
          true = String.contains?(key, ":ssh-ed25519 ")
          {:ok, %{__struct__: GcpCompute.Config}} =
            CrowdControl.Provider.Gce.API.config(project: "ci-project", zone: "us-central1-a")
      end
    '
  )
done
