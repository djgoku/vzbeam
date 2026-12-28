defmodule VzBeam.Home do
  @moduledoc "Resolves $VZBEAM_HOME and bundle paths."

  @spec root() :: Path.t()
  def root do
    case System.get_env("VZBEAM_HOME") do
      nil -> Path.expand("~/.local/share/vzbeam")
      "" -> Path.expand("~/.local/share/vzbeam")
      dir -> dir
    end
  end

  @spec bundle_dir(String.t()) :: Path.t()
  def bundle_dir(name), do: Path.join(root(), name)

  @spec bundles() :: [String.t()]
  def bundles do
    case list_bundles() do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  @doc "Like `bundles/0`, but tells a home that cannot be listed from an empty one."
  @spec list_bundles() :: {:ok, [String.t()]} | {:error, File.posix()}
  def list_bundles do
    case File.ls(root()) do
      {:ok, entries} ->
        {:ok,
         entries
         |> Enum.reject(&String.ends_with?(&1, ".pending"))
         |> Enum.filter(&File.regular?(Path.join([root(), &1, "config.json"])))
         |> Enum.sort()}

      {:error, :enoent} ->
        {:ok, []}

      {:error, _} = error ->
        error
    end
  end

  @spec exists?(String.t()) :: boolean
  def exists?(name) do
    not String.ends_with?(name, ".pending") and
      File.regular?(Path.join([root(), name, "config.json"]))
  end
end
