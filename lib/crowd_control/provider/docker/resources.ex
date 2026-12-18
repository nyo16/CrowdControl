defmodule CrowdControl.Provider.Docker.Resources do
  @moduledoc false

  alias CrowdControl.Backend.Docker.API
  alias CrowdControl.Store

  @attempt "crowd_control.acquire_id"

  # A rejected create gives us nothing to remove. A lost response is different:
  # look up the resource, but only return a rollback target if it carries this
  # request's nonce. Even the same session and owner can be a previous run.
  @type result :: {:ok, String.t()} | {:error, term(), String.t() | nil}

  @spec create(keyword(), :network | :volume | :container, String.t(), map()) :: result()
  def create(config, kind, name, body) do
    attempt = Store.new_key()
    body = put_in(body, ["Labels", @attempt], attempt)

    case post(config, kind, name, body) do
      {:ok, response} ->
        created(kind, name, response, attempt)

      {:error, {:docker, failure} = reason} ->
        target = if ambiguous?(failure), do: lookup(config, kind, name, attempt)
        {:error, reason, target}
    end
  end

  defp post(config, :network, _name, body) do
    # Older Engines need CheckDuplicate. Never turn a 409 into adoption: even
    # an identically named bridge can have different isolation or NAT options.
    API.request(config, :post, "/networks/create", json: Map.put(body, "CheckDuplicate", true))
  end

  defp post(config, :volume, _name, body),
    do: API.request(config, :post, "/volumes/create", json: body)

  defp post(config, :container, name, body),
    do: API.request(config, :post, "/containers/create", params: [name: name], json: body)

  # Unlike networks and containers, volumes/create can return an *existing*
  # volume with a 201. Never mount or delete it on the strength of its name.
  defp created(:volume, name, response, attempt) do
    case response do
      %{"Name" => ^name, "Labels" => %{@attempt => ^attempt}} -> {:ok, name}
      _ -> {:error, {:compose, {:name_conflict, name}}, nil}
    end
  end

  defp created(_kind, _name, %{"Id" => id}, _attempt) when is_binary(id) and id != "",
    do: {:ok, id}

  defp created(_kind, _name, _response, _attempt),
    do: {:error, {:docker, :unexpected_create_response}, nil}

  defp ambiguous?({:http_status, status, _}), do: status >= 500
  defp ambiguous?({kind, _}), do: kind in [:transport, :exception]

  defp lookup(config, kind, name, attempt) do
    path = inspect_path(kind, URI.encode(name, &URI.char_unreserved?/1))

    case API.request(config, :get, path) do
      {:ok, %{"Config" => %{"Labels" => %{@attempt => ^attempt}}, "Id" => id}}
      when kind == :container ->
        id

      {:ok, %{"Labels" => %{@attempt => ^attempt}, "Id" => id}} when kind == :network ->
        id

      {:ok, %{"Labels" => %{@attempt => ^attempt}, "Name" => ^name}} when kind == :volume ->
        name

      _ ->
        nil
    end
  end

  defp inspect_path(:network, name), do: "/networks/" <> name
  defp inspect_path(:volume, name), do: "/volumes/" <> name
  defp inspect_path(:container, name), do: "/containers/#{name}/json"
end
