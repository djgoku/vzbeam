defmodule VzBeam.Commands.ProvisionTest do
  use ExUnit.Case, async: true
  alias VzBeam.Commands.Provision

  setup do
    dir = Path.join(System.tmp_dir!(), "vzbeam-cmd-prov-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "base.json")
    File.write!(path, ~s({"image": "latest", "user": {"password": "hunter22"}}))
    {:ok, path: path}
  end

  defp deps do
    %{
      provision: fn name, config ->
        send(self(), {:provision, name, config})
        {:ok, "done\n"}
      end
    }
  end

  test "loads the config and provisions the named bundle", %{path: path} do
    assert {:ok, "done\n"} = Provision.run(["base", "--config", path], deps())
    assert_received {:provision, "base", %{user: %{password: "hunter22"}}}
  end

  test "usage and config errors stop before provisioning", %{path: path} do
    for args <- [[], ["base"], ["--config", path], ["a", "b", "--config", path]] do
      assert {:error, 2, usage} = Provision.run(args, deps())
      assert IO.iodata_to_binary(usage) =~ "usage: vzbeam provision"
    end

    File.write!(path, "{}")
    assert {:error, 2, message} = Provision.run(["base", "--config", path], deps())
    assert IO.iodata_to_binary(message) =~ "provision: missing `image`"
    refute_received {:provision, _, _}
  end
end
