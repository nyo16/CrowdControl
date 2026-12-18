defmodule CrowdControl.Agent.ClaudeCode.Version do
  @moduledoc false

  require Logger

  alias CrowdControl.Backend.Shell
  alias CrowdControl.CLI

  @probe_timeout 10_000

  def check({:local, executable, env}, opts) do
    case probe(executable, probe_env(env, opts)) do
      {:ok, have} ->
        check_version(have)

      :unknown ->
        Logger.warning("Could not read the Claude Code version; skipping the version gate")
        :ok
    end
  end

  def check({:init, %{"claude_code_version" => have}}, _opts) when is_binary(have),
    do: check_version(have)

  def check({:init, _frame}, _opts), do: :ok

  # System.cmd/3 inherits the host environment. Match Local's release scrub,
  # unsetting inherited names and preserving explicit overrides from :env.
  defp probe_env(env, opts) do
    scrub =
      case Keyword.get(opts, :release_env, :scrub) do
        :inherit ->
          %{}

        _scrub ->
          {unset, path} = Shell.release_scrub(System.get_env())
          scrubbed = Map.new(unset, &{&1, nil})
          if path, do: Map.put(scrubbed, "PATH", path), else: scrubbed
      end

    scrub |> Map.merge(env) |> Map.to_list()
  end

  # Same executable the adapter resolved for the launch; literal argv, no shell.
  # sobelow_skip ["CI.System"]
  defp probe(executable, env) do
    task =
      Task.async(fn ->
        try do
          System.cmd(executable, ["--version"], stderr_to_stdout: true, env: env)
        rescue
          _ in [ErlangError, ArgumentError] -> :error
        end
      end)

    with {:ok, {output, 0}} <-
           Task.yield(task, @probe_timeout) || Task.shutdown(task, :brutal_kill),
         [_, have] <- Regex.run(~r/(\d+\.\d+\.\d+\S*)\s+\(Claude Code\)/, output) do
      {:ok, have}
    else
      _ -> :unknown
    end
  end

  defp check_version(have) do
    need = CLI.min_version()

    case Version.parse(have) do
      {:ok, version} ->
        if Version.compare(version, need) == :lt,
          do: {:error, {:cli_version, have, need}},
          else: :ok

      :error ->
        Logger.warning("Unparsable Claude Code version #{inspect(have)}; skipping the gate")
        :ok
    end
  end
end
