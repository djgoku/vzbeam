defmodule VzBeam.SidecarTest do
  use ExUnit.Case, async: false
  alias VzBeam.Sidecar

  @fake Path.expand("support/fake_vz", __DIR__)

  setup do
    File.chmod!(@fake, 0o755)
    # Isolate VZBEAM_HOME to an empty temp dir so the locate chain's
    # $VZBEAM_HOME/bin/vz step can't pick up a real installed sidecar
    # (e.g. one placed by `mix vz.build`) — keeps these tests hermetic.
    home = Path.join(System.tmp_dir!(), "vzbeam-sidecar-#{System.unique_integer([:positive])}")
    System.put_env("VZBEAM_HOME", home)
    System.put_env("VZBEAM_VZ", @fake)

    on_exit(fn ->
      System.delete_env("VZBEAM_VZ")
      System.delete_env("VZBEAM_HOME")
      File.rm_rf(home)
    end)

    :ok
  end

  # Write a throwaway sidecar that emits `body` (sh) and point VZBEAM_VZ at it.
  defp fake_vz_emitting(body, protocol \\ 3) do
    path = Path.join(System.tmp_dir!(), "fake_vz_emit_#{System.unique_integer([:positive])}")

    File.write!(
      path,
      "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo '{\"type\":\"version\",\"protocol\":#{protocol}}'; exit 0; fi\n" <>
        body
    )

    File.chmod!(path, 0o755)
    System.put_env("VZBEAM_VZ", path)
    on_exit(fn -> File.rm(path) end)
    :ok
  end

  defp current_runner(runner) do
    fn path, args, opts ->
      case args do
        ["--version"] -> {~s({"type":"version","protocol":3}\n), 0}
        _ -> runner.(path, args, opts)
      end
    end
  end

  @restore_args ~w(--ipsw x --disk d --aux a --disk-size 1 --cpu 1 --mem 1)
  @install %{
    name: "obsd",
    iso: "i",
    disk: "d",
    nvram: "n",
    cpu: 2,
    mem: 2_147_483_648,
    resolution: "1920x1200"
  }

  test "locate finds the binary via VZBEAM_VZ" do
    assert {:ok, @fake} = Sidecar.locate()
  end

  test "locate errors when nothing resolves" do
    System.put_env("VZBEAM_VZ", "/no/such/vz")
    assert {:error, :not_found} = Sidecar.locate()
  end

  # $VZBEAM_HOME/bin/vz is shared by every vzbeam on the machine, so a release must
  # prefer the sidecar it bundles: a stale `mix vz.build` there must not shadow it.
  describe "locate order" do
    setup do
      System.delete_env("VZBEAM_VZ")
      priv = Path.join(System.tmp_dir!(), "vzbeam-priv-#{System.unique_integer([:positive])}")
      home_vz = Path.join([System.get_env("VZBEAM_HOME"), "bin", "vz"])

      for path <- [Path.join(priv, "vz"), home_vz] do
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "")
      end

      on_exit(fn -> File.rm_rf(priv) end)
      %{priv: priv, bundled: Path.join(priv, "vz"), home_vz: home_vz}
    end

    test "prefers the bundled sidecar over $VZBEAM_HOME/bin/vz", c do
      assert {:ok, c.bundled} == Sidecar.locate(c.priv)
    end

    test "falls back to $VZBEAM_HOME/bin/vz when nothing is bundled (dev)", c do
      assert {:ok, c.home_vz} == Sidecar.locate({:error, :bad_name})
    end

    test "VZBEAM_VZ still overrides the bundled sidecar", c do
      System.put_env("VZBEAM_VZ", @fake)
      assert {:ok, @fake} == Sidecar.locate(c.priv)
    end
  end

  test "check_version accepts protocol 3 (real subprocess, default runner)" do
    {:ok, path} = Sidecar.locate()
    assert :ok = Sidecar.check_version(path)
  end

  test "check_version validates the given path without re-locating" do
    parent = self()

    runner = fn path, ["--version"], _ ->
      send(parent, {:ran_at, path})
      {~s({"type":"version","protocol":3}\n), 0}
    end

    assert :ok = Sidecar.check_version("/explicit/vz", runner)
    assert_received {:ran_at, "/explicit/vz"}
  end

  test "image_info parses the image event (injected runner)" do
    runner =
      current_runner(fn _p, ["image-info", "latest"], _ ->
        {~s({"type":"image","version":"26.5.1","build":"25F80","url":"u","source":"latest"}\n), 0}
      end)

    assert {:ok, %{version: "26.5.1", build: "25F80", source: "latest"}} =
             Sidecar.image_info("latest", runner)
  end

  test "check_provision accepts what the sidecar accepts" do
    assert :ok = Sidecar.check_provision("/tmp/account.json")
  end

  test "check_provision passes on the framework's message and the path it was given" do
    fake_vz_emitting("""
    echo "{\\"type\\":\\"error\\",\\"domain\\":\\"VZErrorDomain\\",\\"code\\":40002,\\"message\\":\\"$1 $2 refused\\"}"
    exit 1
    """)

    assert {:error, {:vz, "VZErrorDomain", 40002, "check-provision /a.json refused"}} =
             Sidecar.check_provision("/a.json")
  end

  test "reid passes the guest and parses the identity" do
    parent = self()

    runner =
      current_runner(fn _path, ["reid", "--guest", "openbsd"], _opts ->
        send(parent, :openbsd_reid)

        {~s({"type":"reid","machineIdentifier":"GENERIC","macAddress":"5e:11:22:33:44:55"}\n), 0}
      end)

    assert {:ok, %{machine_identifier: "GENERIC", mac_address: "5e:11:22:33:44:55"}} =
             Sidecar.reid(:openbsd, runner)

    assert_received :openbsd_reid
  end

  test "an error event maps to a typed VZ error (real fake_vz, exit 3)" do
    assert {:error, {:vz, "VZErrorDomain", 6, "max VMs"}} = Sidecar.call("errorcase", [])
  end

  test "truncated output surfaces as :unterminated" do
    # no trailing newline
    runner = current_runner(fn _p, _a, _ -> {~s({"type":"image","build":"25F80"}), 0} end)
    assert {:error, :unterminated} = Sidecar.image_info("latest", runner)
  end

  test "non-zero exit dominates a terminal event (spec precedence)" do
    runner =
      current_runner(fn _p, _a, _ ->
        {~s({"type":"image","version":"26","build":"X","url":"u","source":"s"}\n), 1}
      end)

    assert {:error, {:exit, 1}} = VzBeam.Sidecar.image_info("latest", runner)
  end

  test "reid and install reject a stale protocol before invoking their subcommands" do
    fake_vz_emitting(
      """
      echo '{"type":"error","domain":"test","code":99,"message":"subcommand invoked"}'
      exit 99
      """,
      1
    )

    assert {:error, {:incompatible, 1, 3}} = Sidecar.reid(:openbsd)
    assert {:error, {:incompatible, 1, 3}} = Sidecar.install(@install)
  end

  test "stream/4 yields progress events then the restored terminal (real Port + fake_vz)" do
    parent = self()

    assert {:ok, events} =
             Sidecar.stream(
               "restore",
               ~w(--ipsw x --disk d --aux a --disk-size 1 --cpu 1 --mem 1),
               fn ev -> send(parent, {:ev, ev}) end
             )

    assert Enum.any?(events, &match?({:event, "restored", _}, &1))
    assert_received {:ev, {:event, "progress", %{"fraction" => 0.5}}}
  end

  test "restore/1 returns the restored identity over the stream transport" do
    assert {:ok, %{machine_identifier: "RID", build: "25F80", version: "26.5.1"}} =
             Sidecar.restore(%{ipsw: "x", disk: "d", aux: "a", disk_size: 1, cpu: 1, mem: 1})
  end

  test "install streams startup and returns the installed identity" do
    parent = self()

    assert {:ok, %{machine_identifier: "OID", mac_address: "5e:aa:bb:cc:dd:ee"}} =
             Sidecar.install(@install, fn event -> send(parent, event) end)

    assert_received {:event, "install_started", %{"pid" => pid}} when is_integer(pid)
  end

  test "install passes the BEAM parent pid to the sidecar watchdog" do
    argv_file =
      Path.join(System.tmp_dir!(), "vzbeam-install-argv-#{System.unique_integer([:positive])}")

    fake_vz_emitting("""
    printf '%s\n' "$@" > '#{argv_file}'
    echo '{"type":"installed","machineIdentifier":"OID","macAddress":"5e:aa:bb:cc:dd:ee"}'
    exit 0
    """)

    on_exit(fn -> File.rm(argv_file) end)
    assert {:ok, _} = Sidecar.install(@install)
    argv = File.read!(argv_file) |> String.split("\n", trim: true)
    parent_index = Enum.find_index(argv, &(&1 == "--parent-pid"))
    assert Enum.at(argv, parent_index + 1) == System.pid()
    # ...and the bundle name, which the installer window shows in its title.
    name_index = Enum.find_index(argv, &(&1 == "--name"))
    assert name_index && Enum.at(argv, name_index + 1) == "obsd"
  end

  test "install error dominates a prior success-looking event" do
    fake_vz_emitting("""
    echo '{"type":"installed","machineIdentifier":"bad","macAddress":"bad"}'
    echo '{"type":"error","domain":"vz","code":130,"message":"install cancelled"}'
    exit 1
    """)

    assert {:error, {:vz, "vz", 130, "install cancelled"}} = Sidecar.install(@install)
  end

  test "stream rejects a malformed line even when a terminal arrives" do
    fake_vz_emitting("""
    echo 'this is not json'
    echo '{"type":"restored","machineIdentifier":"RID","hardwareModel":"HW","macAddress":"m","version":"26","build":"X"}'
    exit 0
    """)

    assert {:error, {:protocol, :corrupt_stream}} = Sidecar.stream("restore", @restore_args)
  end

  test "stream rejects an oversize line (:noeol) even when a terminal arrives" do
    # A >1 MiB line is delivered as a {:noeol, _} fragment by the port's line mode;
    # the real vz never emits one, so it signals a corrupt/runaway stream.
    fake_vz_emitting("""
    echo '{"type":"restored","machineIdentifier":"RID","hardwareModel":"HW","macAddress":"m","version":"26","build":"X"}'
    head -c 1100000 /dev/zero | tr '\\0' 'A'
    exit 0
    """)

    assert {:error, {:protocol, :corrupt_stream}} = Sidecar.stream("restore", @restore_args)
  end

  test "stream: an explicit error event still dominates a malformed line" do
    fake_vz_emitting("""
    echo 'garbage'
    echo '{"type":"error","domain":"VZErrorDomain","code":6,"message":"max VMs"}'
    exit 1
    """)

    assert {:error, {:vz, "VZErrorDomain", 6, "max VMs"}} =
             Sidecar.stream("restore", @restore_args)
  end

  test "priv_vz/1 guards against :code.priv_dir error (no crash, yields nil)" do
    assert nil == Sidecar.priv_vz({:error, :bad_name})
  end

  test "priv_vz/1 joins the priv dir (charlist or binary) to vz" do
    assert "/x/vz" == Sidecar.priv_vz(~c"/x")
    assert "/x/vz" == Sidecar.priv_vz("/x")
  end

  test "VZBEAM_DEBUG announces the chosen sidecar path to stderr" do
    System.put_env("VZBEAM_DEBUG", "1")
    on_exit(fn -> System.delete_env("VZBEAM_DEBUG") end)
    err = ExUnit.CaptureIO.capture_io(:stderr, fn -> Sidecar.locate() end)
    assert err =~ "using sidecar #{@fake}"
  end
end
