defmodule VzBeam.SshConn do
  @moduledoc "Shared SSH connection helpers: option args + lease IP resolution."
  alias VzBeam.{Keys, Leases}

  # Not from PATH: an ssh shipped by conda or mise fails with "No route to host" on guest IPs.
  @spec exe() :: Path.t()
  def exe, do: "/usr/bin/ssh"

  @spec args(String.t(), String.t()) :: [String.t()]
  # IdentitiesOnly: a full ssh-agent otherwise uses up sshd's attempts before our key.
  def args(ip, user) do
    ["-i", Keys.private(), "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes"] ++
      destination(ip, user)
  end

  @doc "Args for one password login. ssh gets the password from `SSH_ASKPASS`."
  @spec password_args(String.t(), String.t()) :: [String.t()]
  def password_args(ip, user) do
    [
      "-o",
      "BatchMode=no",
      "-o",
      "PubkeyAuthentication=no",
      "-o",
      "PreferredAuthentications=password,keyboard-interactive",
      "-o",
      "NumberOfPasswordPrompts=1"
    ] ++ destination(ip, user)
  end

  defp destination(ip, user) do
    [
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

  @doc "Whether ssh failed because the guest refused the login, so the command never ran."
  @spec login_refused?(String.t(), String.t(), String.t(), non_neg_integer) :: boolean
  def login_refused?(ip, user, out, status),
    do: status == 255 and String.contains?(out, "#{user}@#{ip}: Permission denied (")

  @spec resolve_ip(map, String.t()) :: {:ok, String.t()} | {:error, :no_lease}
  def resolve_ip(manifest, leases) do
    case Leases.lookup_ip(leases, manifest["macAddress"]) do
      nil -> {:error, :no_lease}
      ip -> {:ok, ip}
    end
  end
end
