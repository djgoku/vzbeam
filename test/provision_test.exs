defmodule VzBeam.ProvisionTest do
  use ExUnit.Case, async: false
  alias VzBeam.{GuestConfig, Keys, Pidfile, Provision}

  @mac "5e:aa:bb:cc:dd:ee"
  @password "s3cret-pw'$x"

  setup do
    home = Path.join(System.tmp_dir!(), "vzbeam-provision-#{System.unique_integer([:positive])}")
    System.put_env("VZBEAM_HOME", home)
    bundle = Path.join(home, "base")
    File.mkdir_p!(bundle)
    write_manifest(bundle, %{})
    File.mkdir_p!(Keys.dir())
    File.write!(Keys.private(), "private")
    File.write!(Keys.public(), "ssh-ed25519 AAAA vzbeam\n")

    on_exit(fn ->
      System.delete_env("VZBEAM_HOME")
      File.rm_rf!(home)
    end)

    {:ok, home: home, bundle: bundle}
  end

  defp write_manifest(bundle, extra) do
    File.write!(
      Path.join(bundle, "config.json"),
      Jason.encode!(Map.merge(%{"name" => "base", "macAddress" => @mac}, extra))
    )
  end

  defp config(overrides \\ %{}) do
    struct!(
      %GuestConfig{
        image: "latest",
        cpu: 4,
        mem_gb: 8,
        disk_gb: 64,
        setup: nil,
        user: %GuestConfig.User{
          name: "admin",
          full_name: "Admin",
          password: @password,
          auto_login: true
        }
      },
      overrides
    )
  end

  # A guest as ssh sees it. `key` and `sudo` say what already works.
  defp guest(overrides \\ []) do
    {:ok, pid} =
      Agent.start_link(fn ->
        Map.merge(
          %{
            key: false,
            password: true,
            sudo: false,
            setup_status: 0,
            setup_held: false,
            calls: []
          },
          Map.new(overrides)
        )
      end)

    pid
  end

  defp deps(guest) do
    test = self()

    %{
      boot: fn opts ->
        stat = File.stat!(opts.provision)

        send(
          test,
          {:boot, opts, Bitwise.band(stat.mode, 0o777), Jason.decode!(File.read!(opts.provision))}
        )

        :ok = Pidfile.write(opts.name, System.pid())
        {:ok, "started"}
      end,
      stop: fn name ->
        send(test, {:stop, name})
        {:ok, "stopped"}
      end,
      ssh: fn args, opts -> ssh(guest, args, opts) end,
      stream: fn args ->
        record(guest, {:stream, args, []})
        Agent.get(guest, & &1.setup_status)
      end,
      leases: fn -> "{\n\tip_address=192.168.64.7\n\thw_address=1,#{@mac}\n}\n" end,
      progress: fn io -> send(test, {:progress, IO.iodata_to_binary(io)}) end,
      timeout_ms: 0,
      poll_ms: 1
    }
  end

  defp record(guest, call), do: Agent.update(guest, &%{&1 | calls: &1.calls ++ [call]})

  defp ssh(guest, args, opts) do
    command = List.last(args)
    record(guest, {:ssh, args, opts})
    state = Agent.get(guest, & &1)
    by_password? = "BatchMode=no" in args
    if by_password?, do: ask_password(opts[:env])

    cond do
      by_password? and not state.password ->
        {"Permission denied\n", 255}

      not by_password? and not state.key ->
        {"Permission denied\n", 255}

      command =~ "authorized_keys" ->
        Agent.update(guest, &%{&1 | key: true})
        {"", 0}

      command == "sudo -n true" ->
        {"", if(state.sudo, do: 0, else: 1)}

      command =~ "sudoers" ->
        Agent.update(guest, &%{&1 | sudo: true})
        {"/etc/sudoers.d/vzbeam.tmp: parsed OK\n", 0}

      command =~ "lockf" ->
        {"", if(state.setup_held, do: 75, else: 0)}

      true ->
        {"", 0}
    end
  end

  # What ssh does with the helper, while it still exists.
  defp ask_password(env) do
    env = Map.new(env)
    {answer, 0} = System.cmd(env["SSH_ASKPASS"], ["password:"], env: Map.to_list(env))
    send(self(), {:askpass, env["SSH_ASKPASS_REQUIRE"], answer})
  end

  defp calls(guest), do: Agent.get(guest, & &1.calls)

  defp ran(guest, fragment),
    do: Enum.filter(calls(guest), fn {_, args, _} -> List.last(args) =~ fragment end)

  test "a fresh guest gets the key, sudo, and a shutdown", %{bundle: bundle} do
    guest = guest()

    assert {:ok, message} = Provision.run("base", config(), deps(guest))
    assert IO.iodata_to_binary(message) =~ "ready to clone"

    assert_received {:boot, %{name: "base", headless: true, gui: false}, mode, account}
    assert mode == 0o600

    assert account == %{
             "username" => "admin",
             "fullName" => "Admin",
             "password" => @password,
             "autoLogin" => true
           }

    refute File.exists?(Path.join(bundle, "provision.json"))

    assert [{:ssh, _, install}] = ran(guest, "authorized_keys")
    assert install[:stdin] == {:line, "ssh-ed25519 AAAA vzbeam"}
    assert [{:ssh, _, sudoers}] = ran(guest, "sudoers")
    assert sudoers[:stdin] == {:line, @password}
    assert_received {:stop, "base"}
  end

  test "the password reaches ssh only by environment and stdin" do
    guest = guest()
    assert {:ok, message} = Provision.run("base", config(), deps(guest))

    for {_, args, _} <- calls(guest), arg <- args, do: refute(arg =~ "s3cret")
    refute IO.iodata_to_binary(message) =~ "s3cret"

    for {:progress, line} <- elem(Process.info(self(), :messages), 1),
        do: refute(line =~ "s3cret")

    assert Enum.any?(calls(guest), fn {_, _, opts} ->
             {"VZBEAM_SSH_PASSWORD", @password} in Keyword.get(opts, :env, [])
           end)
  end

  test "ssh is told to ask the helper, which answers with the password" do
    assert {:ok, _} = Provision.run("base", config(), deps(guest()))
    assert_received {:askpass, "force", answer}
    assert answer == @password <> "\n"
  end

  test "every key login offers only vzbeam's key" do
    guest = guest()
    assert {:ok, _} = Provision.run("base", config(), deps(guest))

    for {_, args, _} <- calls(guest), "BatchMode=yes" in args do
      assert "IdentitiesOnly=yes" in args
    end
  end

  test "a guest is given 5 minutes to accept a login" do
    assert Provision.default_deps().timeout_ms == 5 * 60 * 1000
  end

  test "a rerun on a finished guest only boots, checks, and stops" do
    guest = guest(key: true, sudo: true)

    assert {:ok, _} = Provision.run("base", config(), deps(guest))
    assert ran(guest, "authorized_keys") == []
    assert ran(guest, "sudoers") == []
    refute Enum.any?(calls(guest), fn {_, args, _} -> "BatchMode=no" in args end)
    assert_received {:stop, "base"}
  end

  test "a working key without passwordless sudo gets the sudoers rule only" do
    guest = guest(key: true)

    assert {:ok, _} = Provision.run("base", config(), deps(guest))
    assert ran(guest, "authorized_keys") == []
    assert [_] = ran(guest, "sudoers")
  end

  test "a running VM is not booted again, and a leftover provisioning file goes", %{
    bundle: bundle
  } do
    :ok = Pidfile.write("base", System.pid())
    File.write!(Path.join(bundle, "provision.json"), "left by an interrupted run")

    assert {:ok, _} = Provision.run("base", config(), deps(guest(key: true, sudo: true)))
    refute_received {:boot, _, _, _}
    refute File.exists?(Path.join(bundle, "provision.json"))
  end

  test "a failed boot removes the provisioning file and reports the boot error", %{
    bundle: bundle
  } do
    failing = %{
      deps(guest())
      | boot: fn opts ->
          assert File.exists?(opts.provision)
          {:error, 1, "run failed: VZError 1 nope\n"}
        end
    }

    assert {:error, 1, "run failed: VZError 1 nope\n"} =
             Provision.run("base", config(), failing)

    refute File.exists?(Path.join(bundle, "provision.json"))
  end

  test "a busy host lock at the boot passes exit 75 on", %{bundle: bundle} do
    busy = %{deps(guest()) | boot: fn _ -> {:error, 75, "run: busy\n"} end}

    assert {:error, 75, "run: busy\n"} = Provision.run("base", config(), busy)
    refute File.exists?(Path.join(bundle, "provision.json"))
  end

  test "after a restore a busy host lock exits 1, and a script keeps its status", %{
    home: home,
    bundle: bundle
  } do
    busy = %{deps(guest()) | boot: fn _ -> {:error, 75, "run: busy\n"} end}
    assert {:error, 1, "run: busy\n"} = Provision.after_restore("base", config(), busy)
    refute File.exists?(Path.join(bundle, "provision.json"))

    setup = Path.join(home, "setup.sh")
    File.write!(setup, "exit 75")
    script = %{deps(guest()) | stream: fn _ -> 75 end}
    assert {:error, 75, _} = Provision.after_restore("base", config(%{setup: setup}), script)
  end

  test "a login that never works times out with the way to look" do
    guest = guest(password: false)

    assert {:error, 1, message} = Provision.run("base", config(), deps(guest))
    text = IO.iodata_to_binary(message)
    assert text =~ "vzbeam kill base"
    assert text =~ "vzbeam run base --gui"
    assert text =~ "vzbeam rm base"
    refute_received {:stop, _}
  end

  test "a guest older than macOS 27 is told to finish Setup Assistant by hand", %{
    bundle: bundle
  } do
    write_manifest(bundle, %{"image" => %{"version" => "26.5.1"}})

    assert {:error, 1, message} = Provision.run("base", config(), deps(guest(password: false)))
    text = IO.iodata_to_binary(message)
    assert text =~ "needs a macOS 27 guest, and this one is macOS 26"
    assert text =~ "vzbeam run base --gui"
    refute text =~ "restore again"
  end

  test "the provisioning file does not outlive a run that fails", %{bundle: bundle} do
    leftover = Path.join(bundle, "provision.json")
    :ok = Pidfile.write("base", System.pid())

    File.write!(leftover, "secret")
    assert {:error, 1, _} = Provision.run("base", config(), deps(guest(password: false)))
    refute File.exists?(leftover)

    write_manifest(bundle, %{"sshUser" => "deploy"})
    File.write!(leftover, "secret")
    assert {:error, 1, _} = Provision.run("base", config(), deps(guest()))
    refute File.exists?(leftover)
  end

  test "a bundle with no stored user keeps the one that logged in, before the shutdown", %{
    bundle: bundle
  } do
    user = %{config().user | name: "ci"}
    test = self()

    deps = %{
      deps(guest())
      | stop: fn name ->
          {:ok, manifest} = VzBeam.Manifest.read(name)
          send(test, {:stored_at_stop, manifest["sshUser"]})
          {:ok, "stopped"}
        end
    }

    assert {:ok, _} = Provision.run("base", config(%{user: user}), deps)
    assert_received {:stored_at_stop, "ci"}
    manifest = Jason.decode!(File.read!(Path.join(bundle, "config.json")))
    assert manifest["sshUser"] == "ci"
    assert manifest["macAddress"] == @mac
  end

  test "a user that never logs in is not stored", %{bundle: bundle} do
    assert {:error, 1, _} = Provision.run("base", config(), deps(guest(password: false)))
    refute Jason.decode!(File.read!(Path.join(bundle, "config.json")))["sshUser"]
  end

  test "a VM that dies while waiting is reported without waiting out the deadline" do
    deps = %{
      deps(guest())
      | boot: fn _ -> {:ok, "started, then gone"} end,
        timeout_ms: 60_000
    }

    assert {:error, 1, message} = Provision.run("base", config(), deps)
    assert IO.iodata_to_binary(message) =~ "stopped while waiting for SSH"
  end

  test "setup is copied, then run with no stdin", %{home: home} do
    script = Path.join(home, "setup.sh")
    File.write!(script, "#!/bin/sh\n")
    guest = guest()

    assert {:ok, _} = Provision.run("base", config(%{setup: script}), deps(guest))

    assert [{:ssh, check, _}, {:ssh, _, upload}, {:stream, args, _}, {:ssh, remove, _}] =
             ran(guest, ".vzbeam-setup")

    assert List.last(check) =~ "lockf"
    assert upload[:stdin] == {:file, script}
    assert "-n" in args
    assert "IdentitiesOnly=yes" in args
    assert List.last(args) =~ "lockf"
    assert List.last(args) =~ "</dev/null"
    assert List.last(remove) =~ ~S(rm -f "$HOME")
    assert_received {:stop, "base"}
  end

  test "an earlier setup run still going stops before the upload", %{home: home} do
    script = Path.join(home, "setup.sh")
    File.write!(script, "#!/bin/sh\n")
    guest = guest(setup_held: true)

    assert {:error, 1, message} = Provision.run("base", config(%{setup: script}), deps(guest))
    text = IO.iodata_to_binary(message)
    assert text =~ "earlier setup run is still going"
    assert text =~ "wait and rerun"
    assert text =~ "vzbeam kill base"

    refute Enum.any?(calls(guest), fn {kind, _, opts} ->
             kind == :stream or opts[:stdin] == {:file, script}
           end)

    refute_received {:stop, _}
  end

  test "ssh's own failure is not reported as the script's status", %{home: home} do
    script = Path.join(home, "setup.sh")
    File.write!(script, "#!/bin/sh\n")
    guest = guest(setup_status: 255)

    assert {:error, 1, message} = Provision.run("base", config(%{setup: script}), deps(guest))
    text = IO.iodata_to_binary(message)
    assert text =~ "connection to base was lost"
    assert text =~ "may still be running"
    assert text =~ "Rerunning is safe"
    refute text =~ "status 255"
    assert ran(guest, ~S(rm -f "$HOME")) == []
    refute_received {:stop, _}
  end

  test "a setup failure reports its status, keeps the script and leaves the VM running", %{
    home: home
  } do
    script = Path.join(home, "setup.sh")
    File.write!(script, "exit 7\n")
    guest = guest(setup_status: 7)

    assert {:error, 7, message} = Provision.run("base", config(%{setup: script}), deps(guest))
    assert ran(guest, ~S(rm -f "$HOME")) == []

    assert IO.iodata_to_binary(message) =~ "status 7"
    refute_received {:stop, _}
    assert Pidfile.running?("base")
  end

  test "refuses OpenBSD, another user, and a missing bundle before booting", %{bundle: bundle} do
    deps = deps(guest())

    assert {:error, 1, missing} = Provision.run("ghost", config(), deps)
    assert IO.iodata_to_binary(missing) =~ "no such bundle"

    write_manifest(bundle, %{"sshUser" => "deploy"})
    assert {:error, 1, mismatch} = Provision.run("base", config(), deps)
    assert IO.iodata_to_binary(mismatch) =~ "`deploy`"

    write_manifest(bundle, %{"schemaVersion" => 2, "guestOS" => "openbsd"})
    assert {:error, 1, openbsd} = Provision.run("base", config(), deps)
    assert IO.iodata_to_binary(openbsd) =~ "OpenBSD"

    refute_received {:boot, _, _, _}
  end

  describe "ssh stdin" do
    test "supplies a line without putting it in argv", %{home: home} do
      echo = Path.join(home, "echo-ssh")
      File.write!(echo, "#!/bin/sh\necho \"argv:$*\"\ncat\n")
      File.chmod!(echo, 0o755)

      assert {"argv:a b c\n" <> "it's $HOME\n", 0} =
               Provision.ssh(["a b", "c"], [stdin: {:line, "it's $HOME"}], echo)
    end

    test "supplies a file, and nothing by default", %{home: home} do
      file = Path.join(home, "in put")
      File.write!(file, "from the file\n")

      assert {"from the file\n", 0} = Provision.ssh([], [stdin: {:file, file}], "/bin/cat")
      assert {"", 0} = Provision.ssh([], [], "/bin/cat")
    end
  end

  # The script that runs in the guest, run here against a scratch HOME.
  test "installing the key appends it once and keeps what was there", %{home: home} do
    guest = guest()
    assert {:ok, _} = Provision.run("base", config(), deps(guest))
    [{:ssh, args, _}] = ran(guest, "authorized_keys")

    guest_home = Path.join(home, "guest")
    File.mkdir_p!(Path.join(guest_home, ".ssh"))
    keys = Path.join([guest_home, ".ssh", "authorized_keys"])
    File.write!(keys, "ssh-rsa OLD no-trailing-newline")

    for _ <- 1..2 do
      assert {_, 0} =
               Provision.ssh(
                 [List.last(args)],
                 [
                   env: [{"HOME", guest_home}, {"PATH", "/usr/bin:/bin"}],
                   stdin: {:line, "ssh-ed25519 NEW"}
                 ],
                 shell_stub(home)
               )
    end

    assert File.read!(keys) == "ssh-rsa OLD no-trailing-newline\nssh-ed25519 NEW\n"
    assert Bitwise.band(File.stat!(keys).mode, 0o777) == 0o600
  end

  test "the sudoers rule is checked by visudo and then moved into place", %{home: home} do
    {command, stdin} = sudoers_command()
    dir = Path.join(home, "sudoers.d")
    File.mkdir_p!(dir)

    assert {_, 0} = run_sudoers(home, command, dir, stdin, 0)

    rule = Path.join(dir, "vzbeam")
    assert File.ls!(dir) == ["vzbeam"]
    assert File.read!(rule) == "admin ALL=(ALL) NOPASSWD: ALL\n"
    assert Bitwise.band(File.stat!(rule).mode, 0o777) == 0o440

    # What visudo was given: the finished file, under a name sudo ignores.
    assert ["-cf", checked, "-r--r-----", "admin ALL=(ALL) NOPASSWD: ALL"] =
             home |> Path.join("visudo.log") |> File.read!() |> String.split("\n", trim: true)

    assert Path.dirname(checked) == dir
    assert Path.basename(checked) =~ "vzbeam.tmp."
  end

  test "a sudoers rule that visudo rejects never goes live", %{home: home} do
    {command, stdin} = sudoers_command()
    dir = Path.join(home, "sudoers.d")
    File.mkdir_p!(dir)

    assert {_, status} = run_sudoers(home, command, dir, stdin, 1)
    assert status != 0
    assert File.ls!(dir) == []
  end

  defp sudoers_command do
    guest = guest()
    assert {:ok, _} = Provision.run("base", config(), deps(guest))
    [{:ssh, args, opts}] = ran(guest, "sudoers")
    {List.last(args), opts[:stdin]}
  end

  defp run_sudoers(home, command, dir, stdin, visudo_status) do
    bin = Path.join(home, "stubs")
    log = Path.join(home, "visudo.log")

    stub(bin, "sudo", ~S(IFS= read -r _; shift 3; exec "$@"))
    stub(bin, "chown", "exit 0")

    stub(bin, "visudo", """
    { echo "$1"; echo "$2"; ls -l "$2" | cut -c1-10; cat "$2"; } >#{log}
    exit #{visudo_status}
    """)

    Provision.ssh(
      [String.replace(command, "/etc/sudoers.d", dir)],
      [env: [{"PATH", bin <> ":/usr/bin:/bin"}], stdin: stdin],
      shell_stub(home)
    )
  end

  defp stub(dir, name, body) do
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o755)
  end

  # The commands the guest is sent for the setup script, run here against a scratch HOME.
  describe "the setup script in the guest" do
    setup %{home: home} do
      script = Path.join(home, "setup.sh")
      File.write!(script, "#!/bin/sh\necho ran\n")
      guest = guest()
      assert {:ok, _} = Provision.run("base", config(%{setup: script}), deps(guest))

      [check, upload, run, remove] =
        for {_, args, _} <- ran(guest, ".vzbeam-setup"), do: List.last(args)

      guest_home = Path.join(home, "guest")
      File.mkdir_p!(guest_home)
      ssh = shell_stub(home)

      sh = fn command, stdin ->
        opts = [env: [{"HOME", guest_home}, {"PATH", "/usr/bin:/bin"}]]
        Provision.ssh([command], opts ++ stdin, ssh)
      end

      {:ok,
       sh: sh,
       script: script,
       installed: Path.join(guest_home, ".vzbeam-setup"),
       guest_home: guest_home,
       commands: %{check: check, upload: upload, run: run, remove: remove}}
    end

    test "arrives executable, without rewriting the file already there", c do
      File.write!(c.installed, "an earlier run is reading this")
      {:ok, earlier} = File.open(c.installed, [:read])

      assert {_, 0} = c.sh.(c.commands.upload, stdin: {:file, c.script})

      assert IO.read(earlier, :eof) == "an earlier run is reading this"
      assert File.read!(c.installed) == File.read!(c.script)
      assert Bitwise.band(File.stat!(c.installed).mode, 0o777) == 0o700
      assert File.ls!(c.guest_home) == [".vzbeam-setup"]
    end

    @tag :macos
    test "runs under a lock that the check sees without waiting", c do
      assert {_, 0} = c.sh.(c.commands.upload, stdin: {:file, c.script})
      assert {_, 0} = c.sh.(c.commands.check, [])
      assert {"ran\n", 0} = c.sh.(c.commands.run, [])

      File.write!(
        c.installed,
        "#!/bin/sh\ntouch \"$HOME/started\"\nn=0; while [ ! -e \"$HOME/go\" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n+1)); done\n"
      )

      first = Task.async(fn -> c.sh.(c.commands.run, []) end)
      wait_for(Path.join(c.guest_home, "started"))

      assert {_, 75} = c.sh.(c.commands.check, [])
      assert {_, 75} = c.sh.(c.commands.run, [])

      File.write!(Path.join(c.guest_home, "go"), "")
      assert {_, 0} = Task.await(first)
      assert {_, 0} = c.sh.(c.commands.check, [])
    end

    test "is removed after success, with anything an interrupted upload left", c do
      for name <- [".vzbeam-setup", ".vzbeam-setup.a1B2c3", ".vzbeam-setup.lock", "keep"] do
        File.write!(Path.join(c.guest_home, name), "token")
      end

      assert {_, 0} = c.sh.(c.commands.remove, [])
      assert File.ls!(c.guest_home) == ["keep"]
      # Nothing to remove is not an error.
      assert {_, 0} = c.sh.(c.commands.remove, [])
    end
  end

  defp wait_for(path, tries \\ 100) do
    cond do
      File.exists?(path) ->
        :ok

      tries == 0 ->
        flunk("#{path} never appeared")

      true ->
        Process.sleep(50)
        wait_for(path, tries - 1)
    end
  end

  describe "check_account" do
    test "hands the check a private file that is gone afterwards" do
      test = self()

      check = fn path ->
        send(test, {:file, path, File.stat!(path).mode, Jason.decode!(File.read!(path))})
        {:error, :rejected}
      end

      assert {:error, :rejected} = Provision.check_account(config().user, check)
      assert_received {:file, path, mode, %{"username" => "admin", "password" => @password}}
      assert Bitwise.band(mode, 0o777) == 0o600
      refute File.exists?(path)
    end

    test "removes the file even if the check crashes" do
      test = self()

      assert_raise RuntimeError, fn ->
        Provision.check_account(config().user, fn path ->
          send(test, {:file, path})
          raise "sidecar died"
        end)
      end

      assert_received {:file, path}
      refute File.exists?(path)
    end
  end

  # Stands in for ssh: runs the remote command line with a shell, as sshd does.
  defp shell_stub(home) do
    path = Path.join(home, "shell-ssh")
    File.write!(path, "#!/bin/sh\nexec /bin/zsh -f -c \"$1\"\n")
    File.chmod!(path, 0o755)
    path
  end
end
