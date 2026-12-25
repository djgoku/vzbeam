defmodule VzBeam.Commands.Provision do
  @moduledoc "provision <name> --config FILE: finish, or resume, setting up a macOS bundle."
  alias VzBeam.GuestConfig

  @usage "usage: vzbeam provision <name> --config FILE\n"

  @spec run([String.t()]) :: {:ok, iodata} | {:error, non_neg_integer, iodata}
  def run(args), do: run(args, %{provision: &VzBeam.Provision.run/2})

  def run(args, deps) do
    case OptionParser.parse(args, strict: [config: :string]) do
      {[config: path], [name], []} ->
        case GuestConfig.load(path) do
          {:ok, config} -> deps.provision.(name, config)
          {:error, message} -> {:error, 2, ["provision: ", message, "\n"]}
        end

      _ ->
        {:error, 2, @usage}
    end
  end
end
