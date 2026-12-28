defmodule VzBeam.Commands.LsTest do
  use ExUnit.Case, async: false

  setup do
    home = Path.join(System.tmp_dir!(), "vzbeam-#{System.unique_integer([:positive])}")
    System.put_env("VZBEAM_HOME", home)

    base = %{
      "name" => "base",
      "base" => nil,
      "macAddress" => "5e:00",
      "cpuCount" => 4,
      "memoryBytes" => 8_589_934_592,
      "image" => %{"version" => "26.5.1", "build" => "25F80"}
    }

    write_bundle(home, "base", base)

    write_bundle(home, "dev", %{base | "name" => "dev", "base" => "base", "macAddress" => "5e:07"})

    on_exit(fn ->
      System.delete_env("VZBEAM_HOME")
      File.rm_rf!(home)
    end)

    :ok
  end

  defp write_bundle(home, name, map) do
    File.mkdir_p!(Path.join(home, name))
    File.write!(Path.join([home, name, "config.json"]), Jason.encode!(map))
  end

  test "lists bundles with header and rows" do
    {:ok, out} = VzBeam.Commands.Ls.run([], fn -> "" end)
    text = IO.iodata_to_binary(out)
    assert text =~ ~r/NAME\s+STATUS\s+BASE\s+OS/
    assert text =~ "base"
    assert text =~ "dev"
    assert text =~ "26.5.1 (25F80)"
    assert text =~ "stopped"
  end

  test "empty home prints just the header" do
    System.put_env(
      "VZBEAM_HOME",
      Path.join(System.tmp_dir!(), "empty-#{System.unique_integer([:positive])}")
    )

    {:ok, out} = VzBeam.Commands.Ls.run([], fn -> "" end)
    assert IO.iodata_to_binary(out) =~ "NAME"
  end

  test "renders OpenBSD labels and retains rows for invalid manifests" do
    home = System.get_env("VZBEAM_HOME")

    write_bundle(home, "obsd", %{
      "schemaVersion" => 2,
      "guestOS" => "openbsd",
      "name" => "obsd",
      "image" => %{"version" => "7.9"}
    })

    write_bundle(home, "custom", %{
      "schemaVersion" => 2,
      "guestOS" => "openbsd",
      "name" => "custom",
      "image" => %{"sha256" => "abc"}
    })

    write_bundle(home, "future", %{"schemaVersion" => 99, "guestOS" => "macos"})
    write_bundle(home, "unknown", %{"schemaVersion" => 2, "guestOS" => "plan9"})
    File.mkdir_p!(Path.join(home, "malformed"))
    File.write!(Path.join([home, "malformed", "config.json"]), "not-json")

    {:ok, output} = VzBeam.Commands.Ls.run([], fn -> "" end)
    text = IO.iodata_to_binary(output)
    assert text =~ "OpenBSD 7.9"
    assert text =~ ~r/custom\s+stopped.*OpenBSD/
    assert text =~ "future"
    assert text =~ "unsupported schema version 99"
    assert text =~ "unknown"
    assert text =~ "unsupported guest OS plan9"
    assert text =~ "malformed"
    assert text =~ "invalid config.json"
  end

  defp ls_json(count \\ fn -> {:ok, 1} end, leases \\ "") do
    {:ok, out} = VzBeam.Commands.Ls.run(["--json"], fn -> leases end, count)
    out = IO.iodata_to_binary(out)
    assert String.ends_with?(out, "}\n")
    Jason.decode!(out, objects: :ordered_objects)
  end

  defp plain(%Jason.OrderedObject{values: values}),
    do: Map.new(values, fn {key, value} -> {key, plain(value)} end)

  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  defp keys(%Jason.OrderedObject{values: values}), do: Enum.map(values, &elem(&1, 0))

  test "--json gives the host count and every VM, keys in order" do
    :ok = VzBeam.Pidfile.write("dev", System.pid())
    leases = "{\n\tip_address=192.168.64.7\n\thw_address=1,5e:7\n}\n"

    json = ls_json(fn -> {:ok, 2} end, leases)

    assert keys(json) == ["hostMacOSVMs", "vms"]
    assert keys(json["hostMacOSVMs"]) == ["running", "unknownReason"]

    for vm <- json["vms"] do
      assert keys(vm) ==
               ~w(name status base guestOS osVersion ip cpuCount memoryBytes)
    end

    assert plain(json) == %{
             "hostMacOSVMs" => %{"running" => 2, "unknownReason" => nil},
             "vms" => [
               %{
                 "name" => "base",
                 "status" => "stopped",
                 "base" => nil,
                 "guestOS" => "macos",
                 "osVersion" => "26.5.1",
                 "ip" => nil,
                 "cpuCount" => 4,
                 "memoryBytes" => 8_589_934_592
               },
               %{
                 "name" => "dev",
                 "status" => "running",
                 "base" => "base",
                 "guestOS" => "macos",
                 "osVersion" => "26.5.1",
                 "ip" => "192.168.64.7",
                 "cpuCount" => 4,
                 "memoryBytes" => 8_589_934_592
               }
             ]
           }
  end

  # The CLI's output is not UTF-8 when a service runs it without a locale.
  test "--json is ASCII for a name that is not" do
    write_bundle(System.get_env("VZBEAM_HOME"), "café-日本", %{})
    {:ok, out} = VzBeam.Commands.Ls.run(["--json"], fn -> "" end, fn -> {:ok, 0} end)
    out = IO.iodata_to_binary(out)

    assert out =~ ~r/\A[\x00-\x7F]*\z/
    assert "café-日本" in Enum.map(Jason.decode!(out)["vms"], & &1["name"])
  end

  test "--json says why the host count is unknown" do
    json = ls_json(fn -> {:unknown, "no way to tell"} end)

    assert plain(json["hostMacOSVMs"]) == %{
             "running" => nil,
             "unknownReason" => "no way to tell"
           }
  end

  test "--json gives null for wrong types and unusable configs" do
    home = System.get_env("VZBEAM_HOME")

    write_bundle(home, "odd", %{
      "base" => 1,
      "image" => "26.5",
      "macAddress" => 5,
      "cpuCount" => "4",
      "memoryBytes" => 1.5
    })

    File.mkdir_p!(Path.join(home, "broken"))
    File.write!(Path.join([home, "broken", "config.json"]), "not-json")

    vms = Map.new(plain(ls_json()["vms"]), &{&1["name"], &1})
    empty = Map.from_keys(~w(base osVersion ip cpuCount memoryBytes), nil)

    assert vms["odd"] ==
             Map.merge(empty, %{"name" => "odd", "status" => "stopped", "guestOS" => "macos"})

    assert vms["broken"] ==
             Map.merge(empty, %{"name" => "broken", "status" => "stopped", "guestOS" => nil})
  end

  test "--json with a home that does not exist has no VMs" do
    System.put_env("VZBEAM_HOME", Path.join(System.get_env("VZBEAM_HOME"), "nowhere"))
    assert ls_json()["vms"] == []
  end

  test "--json fails when the home cannot be listed, the table stays as it was" do
    file = Path.join(System.get_env("VZBEAM_HOME"), "a-file")
    File.write!(file, "")
    System.put_env("VZBEAM_HOME", file)

    assert {:error, 1, message} =
             VzBeam.Commands.Ls.run(["--json"], fn -> "" end, fn -> {:ok, 0} end)

    message = IO.iodata_to_binary(message)
    assert message =~ file
    assert message =~ "not a directory"

    assert {:ok, table} = VzBeam.Commands.Ls.run([], fn -> "" end)
    assert IO.iodata_to_binary(table) =~ ~r/\ANAME[^\n]*\n\z/
  end

  test "--json takes no other argument, other arguments still give the table" do
    for args <- [["--json", "x"], ["x", "--json"], ["--json", "--json"]] do
      assert VzBeam.Commands.Ls.run(args, fn -> "" end) ==
               {:error, 2, "usage: vzbeam ls [--json]\n"}
    end

    assert {:ok, table} = VzBeam.Commands.Ls.run(["x"], fn -> "" end)
    assert IO.iodata_to_binary(table) =~ "NAME"
  end
end
