defmodule CrowdControl.Session.Options do
  @moduledoc false

  alias CrowdControl.{Agent, Backend, Store}

  defstruct [:session, :backend, :backend_opts, :agent, :agent_opts, :control, :owner]

  # These always come from the outer list. In particular a turn deadline must
  # not become a Docker/Kubernetes request timeout (or vice versa).
  @session ~w(prompt timeout max_prompt_size max_line_bytes max_stream_bytes max_messages)a
  @control ~w(can_use_tool hooks sdk_mcp_servers on_control_request permission_timeout
              interrupt_grace max_pending_control reattach_reply_timeout idle_timeout
              allowed_tools permission_mode)a
  @shared ~w(can_use_tool hooks sdk_mcp_servers allowed_tools permission_mode)a
  @session_only @control -- @shared

  def resolve(opts, key) do
    {session, rest} = Keyword.split(opts, @session)
    {backend, merged} = Backend.resolve(rest)
    owner = merged[:owner] || Store.owner_id()
    {agent, agent_opts, backend_opts} = split_agent(merged, opts, backend)
    backend_opts = Keyword.merge(backend_opts, session_key: key, owner: owner)

    %__MODULE__{
      session: session,
      agent: agent,
      agent_opts: agent_opts,
      control: Keyword.take(merged, @control),
      backend: backend,
      backend_opts: backend_options(backend, backend_opts, agent, agent_opts, session),
      owner: owner
    }
  end

  # No provider or launch configuration is required to recover a live CLI.
  # Pin the selected module even if the original executable was scrubbed.
  def restore(opts) do
    {session, rest} = Keyword.split(opts, @session)
    {backend, merged} = Backend.resolve(rest)
    {agent, agent_opts, _} = split_agent(merged, opts, backend)

    %__MODULE__{
      session: session,
      backend: backend,
      agent: agent,
      agent_opts: agent_opts,
      control: Keyword.take(merged, @control)
    }
  end

  def persisted(opts, resolved) do
    opts
    |> Keyword.put(:agent, resolved.agent)
    |> Keyword.merge(resolved.control)
    |> Store.scrub_opts()
  end

  defp split_agent(merged, outer, backend) do
    agent = Agent.resolve(merged)
    candidates = Keyword.drop(merged, [:agent, :owner, :session_key | @session_only])

    {agent_opts, backend_opts} =
      case Agent.option_keys(agent) do
        :all ->
          # Legacy modules can use arbitrary extension keys, including ones
          # inside the backend tuple. Preserve their custom keys on both sides.
          {candidates,
           Keyword.drop(
             candidates,
             @shared ++ [:api_key, :api_url, :env, :oauth_token, :auth_token, :custom_provider]
           )}

        keys ->
          Keyword.split(candidates, keys)
      end

    {agent_opts, backend_opts} =
      split_provider(backend, merged[:provider], outer[:provider], agent_opts, backend_opts)

    {agent, agent_opts, backend_opts}
  end

  # :provider is both an omp CLI string and Sandboxd's substrate selector.
  # Preserve both even when the backend tuple shadows the outer option.
  defp split_provider(Backend.Sandboxd, cli, selector, agent, backend) when is_binary(cli),
    do: {Keyword.put(agent, :provider, cli), Keyword.put(backend, :provider, selector)}

  defp split_provider(Backend.Sandboxd, selector, cli, agent, backend) do
    agent =
      if is_binary(cli),
        do: Keyword.put(agent, :provider, cli),
        else: Keyword.delete(agent, :provider)

    {agent, Keyword.put(backend, :provider, selector)}
  end

  defp split_provider(_, {_, _} = selector, _, agent, backend),
    do: {Keyword.delete(agent, :provider), Keyword.put(backend, :provider, selector)}

  defp split_provider(_, _, _, agent, backend), do: {agent, backend}

  # Only the file-staging backend needs the agent view. Its provider gets a
  # separate view, never the launch environment, model, prompts or callbacks.
  defp backend_options(Backend.Sandboxd, opts, agent, agent_opts, session) do
    opts
    |> Keyword.merge(Keyword.take(session, [:max_stream_bytes]))
    |> Keyword.merge(agent: agent, agent_opts: agent_opts, session_timeout: session[:timeout])
  end

  # Docker and Kubernetes must still enforce explicit network policy for a
  # custom API endpoint, even though the URL also configures the CLI.
  defp backend_options(backend, opts, _agent, agent_opts, _session)
       when backend in [Backend.Docker, Backend.Kubernetes],
       do: Keyword.merge(opts, Keyword.take(agent_opts, [:api_url]))

  defp backend_options(_backend, opts, _agent, _agent_opts, _session), do: opts
end
