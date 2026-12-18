defmodule CrowdControl.SandboxPath do
  @moduledoc false
  # Sandbox paths are absolute POSIX paths, independent of the host's cwd and
  # home. Never expand traversal away: reject it before constructing a request.
  @spec normalize(Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def normalize("/" <> _ = path) do
    segments = String.split(path, "/", trim: true)

    cond do
      segments == [] -> {:error, "must not be empty"}
      Enum.any?(segments, &(&1 in [".", ".."])) -> {:error, "must not contain . or .. segments"}
      String.contains?(path, "\0") -> {:error, "must not contain null bytes"}
      true -> {:ok, "/" <> Enum.join(segments, "/")}
    end
  end

  def normalize(path) when is_binary(path), do: {:error, "must be absolute"}
end
