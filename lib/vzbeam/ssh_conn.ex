defmodule VzBeam.SshConn do
  @moduledoc "Shared SSH connection helpers: option args + lease IP resolution."
  alias VzBeam.{Keys, Leases}

  # Not from PATH: an ssh shipped by conda or mise fails with "No route to host" on guest IPs.
  @spec exe() :: Path.t()
  def exe, do: "/usr/bin/ssh"

  @spec args(String.t(), String.t()) :: [String.t()]
  # IdentitiesOnly: a full ssh-agent otherwise uses up sshd's attempts before our key.
  def args(ip, user) do
    [
      "-i",
      Keys.private(),
      "-o",
      "IdentitiesOnly=yes",
      "-o",
      "BatchMode=yes",
      "-o",
      "StrictHostKeyChecking=no",
      "-o",
      "UserKnownHostsFile=/dev/null",
      "-o",
      "LogLevel=ERROR",
      "-o",
      "ConnectTimeout=5",
      "#{user}@#{ip}"
    ]
  end

  @spec resolve_ip(map, String.t()) :: {:ok, String.t()} | {:error, :no_lease}
  def resolve_ip(manifest, leases) do
    case Leases.lookup_ip(leases, manifest["macAddress"]) do
      nil -> {:error, :no_lease}
      ip -> {:ok, ip}
    end
  end
end
