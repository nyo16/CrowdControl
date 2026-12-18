# Dedicated VM: MIX_ENV=test mix run --no-start test/smoke/example_startup.exs
# Fill the only slot before evaluating the examples. No CLI, API key or
# cluster is needed, and a MatchError/CaseClauseError is not a useful report.
import ExUnit.Assertions

Application.put_env(:crowd_control, :max_sessions, 1)
Application.put_env(:crowd_control, :docker_host, "invalid://offline")
{:ok, _} = Application.ensure_all_started(:crowd_control)
{:ok, busy} = CrowdControl.start_session(executable: CrowdControl.TestHelpers.fake_cli_path())

try do
  System.put_env("ANTHROPIC_API_KEY", "unused")
  System.put_env("PATH", "")

  for name <-
        ~w(single_session streaming multi_turn parallel_models omp_agent omp_custom_provider kubernetes_task) do
    assert_raise Mix.Error, ~r/max_sessions_reached/, fn ->
      Code.eval_file("examples/#{name}.exs")
    end
  end

  # This example provisions directly rather than going through the supervisor.
  assert_raise Mix.Error, ~r/bad_host/, fn -> Code.eval_file("examples/sandbox_lifecycle.exs") end
  assert Process.alive?(busy)
after
  CrowdControl.stop_all([busy])
end
