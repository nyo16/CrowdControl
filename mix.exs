defmodule CrowdControl.MixProject do
  use Mix.Project

  # The last published release. CI rewrites this from the tag before it builds
  # the package (.github/workflows/ci.yml, "Set version from tag"), so the tag
  # is what Hex sees — but git and path dependencies read the literal, and a
  # local `mix hex.publish --dry-run` reports it. Left stale at 0.1.0 after
  # 0.1.1 shipped, both of those lied.
  @version "0.5.2"
  @source_url "https://github.com/nyo16/CrowdControl"

  def project do
    [
      app: :crowd_control,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: description(),
      package: package(),
      docs: docs(),
      test_coverage: [tool: ExCoveralls],
      dialyzer: [
        # :ex_unit for test/support, which dialyzer sees under MIX_ENV=test
        # (CI's env): `CrowdControl.K8sLive` reads ExUnit.configuration/0.
        plt_add_apps: [:mix, :ex_unit],
        flags: [:error_handling, :unknown, :missing_return, :extra_return]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {CrowdControl.Application, []}
    ]
  end

  def cli do
    [
      preferred_envs: [
        coveralls: :test,
        "coveralls.html": :test,
        "coveralls.json": :test,
        "coveralls.github": :test,
        docs: :dev,
        sobelow: :dev,
        "hex.audit": :dev,
        "deps.audit": :dev
      ]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Orchestrate Claude Code and omp CLI instances in parallel from Elixir, " <>
      "with zero-zombie subprocess management, structured JSON/RPC I/O, and Docker hardening."
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      maintainers: ["Niko Maroulis"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/master/CHANGELOG.md",
        "Security" => "#{@source_url}/blob/master/SECURITY.md"
      },
      # CONTRIBUTING.md is here because `docs.extras` names it: without it in the
      # tarball, `mix docs` fails for anyone who unpacks the package.
      files: ~w(lib docs mix.exs README.md CHANGELOG.md CONTRIBUTING.md LICENSE SECURITY.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_url: @source_url,
      source_ref: "v#{@version}",
      extras: [
        "README.md",
        "docs/architecture.md",
        "docs/sandboxes.md",
        "docs/providers.md",
        "docs/operations.md",
        "CHANGELOG.md",
        "SECURITY.md",
        "CONTRIBUTING.md"
      ],
      groups_for_extras: [
        Guides: ~r/^docs\//
      ],
      groups_for_modules: [
        Core: [
          CrowdControl,
          CrowdControl.Session,
          CrowdControl.Result,
          CrowdControl.Error,
          CrowdControl.RateLimit,
          CrowdControl.Retry,
          CrowdControl.Telemetry
        ],
        Agents: [
          CrowdControl.Agent,
          CrowdControl.Agent.ClaudeCode,
          CrowdControl.Agent.Omp,
          CrowdControl.SdkMcp
        ],
        Backends: [
          CrowdControl.Backend,
          CrowdControl.Backend.Local,
          CrowdControl.Backend.Docker,
          CrowdControl.Backend.Kubernetes,
          CrowdControl.Backend.Sandboxd
        ],
        Providers: [
          CrowdControl.Provider,
          CrowdControl.Provider.Endpoint,
          CrowdControl.Provider.Docker,
          CrowdControl.Provider.Compose,
          CrowdControl.Service
        ],
        # CrowdControl.Preset.YAML is @moduledoc false, so it stays out.
        Presets: [
          CrowdControl.Preset,
          CrowdControl.Preset.Browser,
          CrowdControl.Preset.EgressProxy,
          CrowdControl.Preset.LogShipper
        ],
        Persistence: [
          CrowdControl.Store,
          CrowdControl.Store.ETS,
          CrowdControl.Store.DETS,
          CrowdControl.Reaper
        ],
        # CrowdControl.Application is deliberately absent: it is @moduledoc false,
        # so listing it here groups a module that never renders.
        Internal: [
          CrowdControl.CLI,
          CrowdControl.Protocol,
          CrowdControl.Backend.Shell,
          CrowdControl.Backend.Credentials,
          CrowdControl.Backend.Docker.API,
          CrowdControl.Backend.Docker.Demux,
          CrowdControl.Backend.Docker.HostConfig,
          CrowdControl.Backend.Kubernetes.API,
          CrowdControl.Backend.Kubernetes.Drain,
          CrowdControl.Backend.Kubernetes.Files,
          CrowdControl.Backend.Kubernetes.Services,
          CrowdControl.VersionGate,
          CrowdControl.Backend.Sandboxd.API
        ]
      ]
    ]
  end

  defp deps do
    [
      {:net_runner, "~> 1.2"},
      # Docker and Sandboxd use Req directly. Keep the wider range for users
      # who don't need Kubernetes (which requires Req 0.7).
      {:req, "~> 0.5", optional: true},
      # Kubereq 0.4.5 changed the exec/log model — its Req adapter answers a
      # synthetic 101 and casts the real request to the connection process, so a
      # rejected upgrade is reported *asynchronously* and its crash report
      # carries the whole %Req.Request{}. Both consequences are handled:
      # CrowdControl.Backend.Kubernetes.API normalizes the async failure, and
      # CrowdControl.LogRedactor keeps the kubeconfig out of the log.
      {:kubereq, "~> 0.4.5", optional: true},
      # CrowdControl.Telemetry no-ops when :telemetry is absent.
      {:telemetry, "~> 1.0", optional: true},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:stream_data, "~> 1.1", only: :test},
      {:excoveralls, "~> 0.18", only: :test},
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
