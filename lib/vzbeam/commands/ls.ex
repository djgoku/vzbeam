defmodule VzBeam.Commands.Ls do
  @moduledoc "ls — table of bundles, or JSON for programs with `--json`."
  alias VzBeam.{Home, HostVms, Manifest, Pidfile, Leases, Disk, GuestPolicy}

  @header ["NAME", "STATUS", "BASE", "OS", "IP", "CPU", "MEM", "DISK"]

  @spec run([String.t()]) :: {:ok, iodata} | {:error, non_neg_integer, iodata}
  def run(args), do: run(args, &Leases.read/0)

  @spec run([String.t()], (-> String.t()), (-> {:ok, non_neg_integer} | {:unknown, String.t()})) ::
          {:ok, iodata} | {:error, non_neg_integer, iodata}
  def run(args, read_leases, count_host_vms \\ &HostVms.running_macos/0)

  def run(["--json"], read_leases, count_host_vms), do: json(read_leases, count_host_vms)

  def run(args, read_leases, _count_host_vms) do
    if "--json" in args do
      {:error, 2, "usage: vzbeam ls [--json]\n"}
    else
      leases = read_leases.()
      rows = Enum.map(Home.bundles(), &row(&1, leases))
      {:ok, VzBeam.Table.render([@header | rows])}
    end
  end

  defp json(read_leases, count_host_vms) do
    case Home.list_bundles() do
      {:ok, names} ->
        leases = read_leases.()

        document =
          object(
            hostMacOSVMs: host_vms(count_host_vms.()),
            vms: Enum.map(names, &entry(&1, leases))
          )

        {:ok, [Jason.encode!(document, pretty: true, escape: :unicode_safe), "\n"]}

      {:error, reason} ->
        {:error, 1,
         ["ls: cannot list ", Home.root(), ": ", to_string(:file.format_error(reason)), "\n"]}
    end
  end

  # Jason keeps the key order of an OrderedObject, not of a map.
  defp object(pairs), do: Jason.OrderedObject.new(pairs)

  defp host_vms({:ok, count}), do: object(running: count, unknownReason: nil)
  defp host_vms({:unknown, reason}), do: object(running: nil, unknownReason: reason)

  defp entry(name, leases) do
    manifest =
      case Manifest.read(name) do
        {:ok, manifest} -> manifest
        {:error, _} -> %{}
      end

    object(
      name: name,
      status: status(name),
      base: string(manifest["base"]),
      guestOS: manifest["guestOS"],
      osVersion: os_version(manifest),
      ip: lease_ip(manifest, leases),
      cpuCount: integer(manifest["cpuCount"]),
      memoryBytes: integer(manifest["memoryBytes"])
    )
  end

  defp os_version(%{"image" => %{"version" => version}}), do: string(version)
  defp os_version(_), do: nil

  defp string(value), do: if(is_binary(value), do: value)
  defp integer(value), do: if(is_integer(value), do: value)

  defp status(name), do: if(Pidfile.running?(name), do: "running", else: "stopped")

  defp lease_ip(%{"macAddress" => mac}, leases) when is_binary(mac),
    do: Leases.lookup_ip(leases, mac)

  defp lease_ip(_, _), do: nil

  defp row(name, leases) do
    case Manifest.read(name) do
      {:ok, manifest} -> valid_row(name, manifest, leases)
      {:error, reason} -> invalid_row(name, reason)
    end
  end

  defp valid_row(name, manifest, leases) do
    [
      name,
      status(name),
      manifest["base"] || "-",
      GuestPolicy.os_label(manifest, manifest["image"] || %{}),
      lease_ip(manifest, leases) || "-",
      to_string(manifest["cpuCount"] || "-"),
      mem(manifest["memoryBytes"]),
      Disk.gb(Disk.size(Path.join(Home.bundle_dir(name), "disk.img")))
    ]
  end

  defp invalid_row(name, reason) do
    [
      name,
      status(name),
      "-",
      describe_manifest_error(reason),
      "-",
      "-",
      "-",
      Disk.gb(Disk.size(Path.join(Home.bundle_dir(name), "disk.img")))
    ]
  end

  defp describe_manifest_error(:invalid_manifest), do: Manifest.describe_error(:invalid_manifest)

  defp describe_manifest_error({:unsupported_schema, _} = reason),
    do: Manifest.describe_error(reason)

  defp describe_manifest_error({:unsupported_guest, _} = reason),
    do: Manifest.describe_error(reason)

  defp describe_manifest_error(reason), do: inspect(reason)

  defp mem(bytes) when is_number(bytes), do: "#{trunc(bytes / (1024 * 1024 * 1024))}G"
  defp mem(_), do: "-"
end
