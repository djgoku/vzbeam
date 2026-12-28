defmodule VzBeam.HostVms do
  @moduledoc "Counts the running macOS VMs of every app on this Mac that uses Virtualization.framework."

  # Every VM of the framework is one process with this executable name.
  @vm_process "com.apple.Virtualization.VirtualMachine"

  @type deps :: %{cmd: function, os_version: (-> term)}

  @spec running_macos(deps) :: {:ok, non_neg_integer} | {:unknown, String.t()}
  def running_macos(deps \\ default_deps()) do
    with :ok <- check_os(deps.os_version.()),
         {:ok, pids} <- vm_pids(deps.cmd) do
      count(pids, deps.cmd)
    end
  end

  # Darwin 27 is macOS 27, the only release the AVPLock rule was checked on.
  defp check_os({27, _, _}), do: :ok
  defp check_os(_), do: {:unknown, "counting macOS VMs is only supported on macOS 27"}

  defp count([], _cmd), do: {:ok, 0}

  defp count(pids, cmd) do
    with {:ok, open} <- open_files(pids, cmd),
         :ok <- require_all_seen(Enum.reject(pids, &Map.has_key?(open, &1)), cmd) do
      {:ok, Enum.count(pids, &macos_vm?(Map.get(open, &1, [])))}
    end
  end

  # A macOS (Apple Virtual Platform) VM holds an AVPLock file. A Linux or EFI VM does not.
  defp macos_vm?(paths), do: Enum.any?(paths, &String.ends_with?(&1, ".AVPLock"))

  # A VM with no visible files has either exited or belongs to another user.
  defp require_all_seen([], _cmd), do: :ok

  defp require_all_seen(unseen, cmd) do
    with {:ok, pids} <- vm_pids(cmd) do
      if Enum.any?(unseen, &(&1 in pids)),
        do: {:unknown, "a VM process hides its open files, so it may belong to another user"},
        else: :ok
    end
  end

  defp vm_pids(cmd) do
    case exec(cmd, "/bin/ps", ["-axww", "-o", "pid=,comm="]) do
      {:ok, {out, 0}} -> {:ok, parse_ps(out)}
      _ -> {:unknown, "ps failed, so the VM processes could not be listed"}
    end
  end

  # lsof exits 1 if any pid is gone or belongs to another user, so the caller judges by pid.
  defp open_files(pids, cmd) do
    args = ["-bnPwl", "-a", "-p", Enum.join(pids, ","), "-d", "0-999999", "-Ffpn"]

    case exec(cmd, "/usr/sbin/lsof", args) do
      {:ok, {out, _status}} -> {:ok, parse_lsof(out)}
      :error -> {:unknown, "lsof could not run, so the open files of the VMs could not be read"}
    end
  end

  defp exec(cmd, path, args) do
    {:ok, cmd.(path, args, [])}
  rescue
    ErlangError -> :error
  end

  defp parse_ps(out) do
    for line <- String.split(out, "\n", trim: true),
        [pid, path] <- [String.split(String.trim_leading(line), " ", parts: 2)],
        Path.basename(String.trim(path)) == @vm_process,
        do: pid
  end

  # `-F` output is a `p<pid>` line, then `f<fd>` and `n<name>` lines for each file.
  # Only a pid with at least one fd gets a key.
  defp parse_lsof(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.reduce({nil, %{}}, fn
      "p" <> pid, {_, open} -> {pid, open}
      "f" <> _, {pid, open} -> {pid, Map.put_new(open, pid, [])}
      "n" <> path, {pid, open} -> {pid, Map.update(open, pid, [path], &[path | &1])}
      _, acc -> acc
    end)
    |> elem(1)
  end

  defp default_deps, do: %{cmd: &System.cmd/3, os_version: &:os.version/0}
end
