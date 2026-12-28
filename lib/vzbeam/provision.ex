defmodule VzBeam.Provision do
  @moduledoc """
  Take a restored macOS bundle to a stopped, clonable base: first boot with an account,
  SSH key, passwordless sudo, setup script, shutdown.

  No progress is saved. Every step checks the guest or is safe to repeat, so a rerun
  after a failure resumes.
  """
  alias VzBeam.{
    Commands,
    GuestConfig,
    GuestPolicy,
    Home,
    Keys,
    Leases,
    Manifest,
    Pidfile,
    Shell,
    Sidecar,
    SshConn
  }

  @login_timeout_ms 5 * 60_000
  @poll_ms 5_000
  @password_env "VZBEAM_SSH_PASSWORD"

  @install_key ~S"""
  set -eu
  umask 077
  mkdir -p "$HOME/.ssh"
  f="$HOME/.ssh/authorized_keys"
  touch "$f"
  IFS= read -r key
  if ! grep -qxF -- "$key" "$f"; then
    [ -z "$(tail -c 1 "$f")" ] || echo >>"$f"
    printf '%s\n' "$key" >>"$f"
  fi
  chmod 700 "$HOME/.ssh"
  chmod 600 "$f"
  """

  # sudo ignores files in sudoers.d with a dot in the name, so the rule is not live
  # until visudo has accepted it and it has been renamed.
  @sudoers_script ~S"""
  set -eu
  umask 077
  f=$(mktemp /etc/sudoers.d/vzbeam.tmp.XXXXXX)
  trap 'rm -f "$f"' EXIT
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$1" >"$f"
  chown root:wheel "$f"
  chmod 0440 "$f"
  visudo -cf "$f"
  mv -f "$f" /etc/sudoers.d/vzbeam
  """

  # Renamed into place, so a script an earlier run is still executing is never rewritten.
  @upload_setup ~S"""
  set -eu
  umask 077
  f=$(mktemp "$HOME/.vzbeam-setup.XXXXXX")
  trap 'rm -f "$f"' EXIT
  cat >"$f"
  chmod 700 "$f"
  mv -f "$f" "$HOME/.vzbeam-setup"
  """

  # The guest keeps running the script when the host side is interrupted; the lock shows it.
  @lockf ~S(/usr/bin/lockf -k -t 0 "$HOME/.vzbeam-setup.lock")
  @check_setup_idle @lockf <> " /usr/bin/true"
  @run_setup "exec " <> @lockf <> ~S( "$HOME/.vzbeam-setup" </dev/null)
  # EX_TEMPFAIL from lockf: someone else holds the lock.
  @lock_held 75

  # The script may hold secrets, and every clone would inherit it.
  @remove_setup ~S(rm -f "$HOME"/.vzbeam-setup*)

  @spec run(String.t(), GuestConfig.t(), map) ::
          {:ok, iodata} | {:error, non_neg_integer, iodata}
  def run(name, %GuestConfig{} = config, deps \\ default_deps()) do
    case provision(name, config, deps) do
      :ok -> {:ok, ["provisioned ", name, "; it is stopped and ready to clone\n"]}
      {:error, reason} -> error(reason, name)
      # boot and stop report their own failures, already worded.
      {:error, _, _} = error -> error
    end
  end

  @doc """
  `run/3` for `new --config`. The bundle exists by now, so `new` cannot be run again, and a
  busy lock at the boot exits 1.
  """
  @spec after_restore(String.t(), GuestConfig.t(), map) ::
          {:ok, iodata} | {:error, non_neg_integer, iodata}
  def after_restore(name, config, deps \\ default_deps()) do
    boot = fn opts ->
      with {:error, _status, message} <- deps.boot.(opts), do: {:error, 1, message}
    end

    run(name, config, %{deps | boot: boot})
  end

  @doc "Ask the framework whether it accepts this account, before anything costly depends on it."
  @spec check_account(GuestConfig.User.t(), (Path.t() -> :ok | {:error, term})) ::
          :ok | {:error, term}
  def check_account(user, check \\ &Sidecar.check_provision/1) do
    with_temp_dir(fn dir ->
      path = Path.join(dir, "provision.json")
      with :ok <- write_private(path, provisioning_json(user)), do: check.(path)
    end)
  end

  defp provision(name, config, deps) do
    # An interrupted run can leave the file, password included.
    File.rm(provision_path(name))

    with {:ok, manifest} <- Manifest.read_or(name, :no_such_bundle),
         :ok <- require_macos(manifest),
         :ok <- require_same_user(manifest, config.user.name),
         {:ok, _} <- Keys.ensure(),
         :ok <- ensure_booted(name, config.user, deps) do
      with_askpass(fn askpass ->
        session = %{name: name, manifest: manifest, config: config, askpass: askpass, deps: deps}

        with {:ok, ip, login} <- await_login(session),
             :ok <- record_user(name, config.user.name),
             :ok <- authorize_key(session, ip, login),
             :ok <- grant_sudo(session, ip),
             :ok <- run_setup(session, ip),
             :ok <- remove_setup(session, ip) do
          shut_down(session)
        end
      end)
    end
  end

  @doc false
  # ssh through sh, which supplies stdin: a line that must stay out of argv, or a file.
  def ssh(args, opts, exe \\ SshConn.exe()) do
    env = Keyword.get(opts, :env, [])

    {script, args, env} =
      case Keyword.get(opts, :stdin) do
        nil ->
          {~S(exec "$0" "$@" </dev/null), args, env}

        {:line, line} ->
          {~S(printf '%s\n' "$VZBEAM_STDIN" | "$0" "$@"), args, [{"VZBEAM_STDIN", line} | env]}

        {:file, path} ->
          {~S(f=$1; shift; exec "$0" "$@" <"$f"), [path | args], env}
      end

    System.cmd("/bin/sh", ["-c", script, exe | args], env: env, stderr_to_stdout: true)
  end

  defp require_macos(manifest) do
    case GuestPolicy.guest(manifest) do
      :macos -> :ok
      :openbsd -> {:error, :openbsd}
    end
  end

  defp require_same_user(manifest, user) do
    case manifest["sshUser"] do
      stored when stored in [nil, user] -> :ok
      other -> {:error, {:user_mismatch, other, user}}
    end
  end

  # A bundle from `new --image` stores no user until one has logged in. The manifest is
  # read again: the wait for that login is long enough for `set` to have changed it.
  defp record_user(name, user) do
    case Manifest.read(name) do
      {:ok, %{"sshUser" => stored}} when is_binary(stored) ->
        :ok

      {:ok, manifest} ->
        Manifest.write_to(Manifest.path(name), Map.put(manifest, "sshUser", user))

      error ->
        error
    end
  end

  # --- boot -----------------------------------------------------------------
  defp ensure_booted(name, user, deps) do
    if Pidfile.running?(name) do
      :ok
    else
      path = provision_path(name)

      try do
        with :ok <- write_private(path, provisioning_json(user)) do
          deps.progress.(["booting ", name, "\n"])

          opts = %{
            name: name,
            gui: false,
            headless: true,
            resolution: nil,
            share: nil,
            iso: nil,
            provision: path
          }

          case deps.boot.(opts) do
            {:ok, _} -> :ok
            error -> error
          end
        end
      after
        File.rm(path)
      end
    end
  end

  defp provision_path(name), do: Path.join(Home.bundle_dir(name), "provision.json")

  defp provisioning_json(user) do
    Jason.encode!(%{
      "username" => user.name,
      "fullName" => user.full_name,
      "password" => user.password,
      "autoLogin" => user.auto_login
    })
  end

  # The mode is set while the file is still empty.
  defp write_private(path, body) do
    File.rm(path)

    with :ok <- File.write(path, "", [:exclusive]),
         :ok <- File.chmod(path, 0o600) do
      File.write(path, body)
    end
  end

  # --- login ----------------------------------------------------------------
  # The guest sends no "ready" signal: a successful SSH login is the signal.
  defp await_login(%{name: name, deps: deps} = session) do
    deps.progress.(["waiting for SSH on ", name, " (up to 5 minutes)\n"])
    poll_login(session, System.monotonic_time(:millisecond) + deps.timeout_ms)
  end

  defp poll_login(%{name: name, deps: deps} = session, deadline) do
    cond do
      not Pidfile.running?(name) ->
        {:error, :vm_stopped}

      result = try_login(session) ->
        result

      System.monotonic_time(:millisecond) >= deadline ->
        version = session.manifest["image"]["version"]
        {:error, {:login_timeout, GuestPolicy.major_version(version)}}

      true ->
        Process.sleep(deps.poll_ms)
        poll_login(session, deadline)
    end
  end

  defp try_login(%{manifest: manifest, deps: deps} = session) do
    case SshConn.resolve_ip(manifest, deps.leases.()) do
      {:ok, ip} ->
        cond do
          match?({_, 0}, with_key(session, ip, "true")) -> {:ok, ip, :key}
          match?({_, 0}, with_password(session, ip, "true")) -> {:ok, ip, :password}
          true -> nil
        end

      {:error, :no_lease} ->
        nil
    end
  end

  defp with_key(session, ip, command, opts \\ []) do
    session.deps.ssh.(SshConn.args(ip, session.config.user.name) ++ [command], opts)
  end

  defp with_password(session, ip, command, opts \\ []) do
    env = [
      {"SSH_ASKPASS", session.askpass},
      {"SSH_ASKPASS_REQUIRE", "force"},
      {@password_env, session.config.user.password}
    ]

    args = SshConn.password_args(ip, session.config.user.name) ++ [command]
    session.deps.ssh.(args, [env: env] ++ opts)
  end

  defp with_askpass(fun) do
    with_temp_dir(fn dir ->
      helper = Path.join(dir, "askpass")
      File.write!(helper, "#!/bin/sh\nprintf '%s\\n' \"$#{@password_env}\"\n")
      File.chmod!(helper, 0o700)
      fun.(helper)
    end)
  end

  defp with_temp_dir(fun) do
    template = Path.join(System.tmp_dir!(), "vzbeam-provision.XXXXXX")

    case System.cmd("mktemp", ["-d", template], stderr_to_stdout: true) do
      {out, 0} ->
        dir = String.trim(out)

        try do
          fun.(dir)
        after
          File.rm_rf(dir)
        end

      {out, _} ->
        {:error, {:mktemp_failed, String.trim(out)}}
    end
  end

  # --- guest setup ------------------------------------------------------------
  defp authorize_key(_session, _ip, :key), do: :ok

  defp authorize_key(session, ip, :password) do
    session.deps.progress.("installing the SSH key\n")
    public = Keys.public() |> File.read!() |> String.trim()

    with :ok <-
           step(
             "install the SSH key",
             with_password(session, ip, sh(@install_key), stdin: {:line, public})
           ) do
      step("log in with the installed SSH key", with_key(session, ip, "true"))
    end
  end

  defp grant_sudo(session, ip) do
    case with_key(session, ip, "sudo -n true") do
      {_, 0} ->
        :ok

      _ ->
        session.deps.progress.("granting passwordless sudo\n")
        command = "sudo -S -p '' " <> sh(@sudoers_script, [session.config.user.name])
        opts = [stdin: {:line, session.config.user.password}]
        step("grant passwordless sudo", with_key(session, ip, command, opts))
    end
  end

  # The guest's login shell is zsh; the scripts are written for sh.
  defp sh(script), do: "/bin/sh -c " <> Shell.quote_arg(script)
  defp sh(script, args), do: sh(script) <> " sh " <> Shell.join(args)

  defp run_setup(%{config: %{setup: nil}}, _ip), do: :ok

  defp run_setup(%{config: %{setup: setup}, deps: deps} = session, ip) do
    with :ok <- require_setup_idle(session, ip),
         deps.progress.(["running ", Path.basename(setup), " in the guest\n"]),
         upload = with_key(session, ip, sh(@upload_setup), stdin: {:file, setup}),
         :ok <- step("copy the setup script", upload) do
      args =
        ["-n", "-o", "ServerAliveInterval=15"] ++
          SshConn.args(ip, session.config.user.name) ++ [@run_setup]

      case deps.stream.(args) do
        0 -> :ok
        # ssh's own status for a failed connection, not the script's.
        255 -> {:error, :connection_lost}
        status -> {:error, {:setup_failed, status}}
      end
    end
  end

  defp require_setup_idle(session, ip) do
    case with_key(session, ip, @check_setup_idle) do
      {_, @lock_held} -> {:error, :setup_running}
      result -> step("check for an earlier setup run", result)
    end
  end

  defp remove_setup(session, ip),
    do: step("remove the setup script", with_key(session, ip, sh(@remove_setup)))

  defp shut_down(%{name: name, deps: deps}) do
    deps.progress.(["stopping ", name, "\n"])

    case deps.stop.(name) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp step(_what, {_, 0}), do: :ok
  defp step(what, {out, status}), do: {:error, {:step_failed, what, status, String.trim(out)}}

  # --- errors ---------------------------------------------------------------
  defp error(:no_such_bundle, _name), do: fail("no such bundle")
  defp error(:openbsd, name), do: fail([name, " is an OpenBSD bundle; only macOS is supported"])

  defp error({:user_mismatch, stored, wanted}, name),
    do:
      fail([
        "the config's user `",
        wanted,
        "` differs from the SSH user of ",
        name,
        ", `",
        stored,
        "`"
      ])

  defp error(:vm_stopped, name),
    do:
      fail([
        name,
        " stopped while waiting for SSH; see ",
        Path.join(Home.bundle_dir(name), "run.log")
      ])

  defp error({:login_timeout, major}, name),
    do:
      fail([
        "no SSH login on ",
        name,
        " within 5 minutes. ",
        login_timeout_advice(name, major)
      ])

  defp error(:setup_running, name),
    do:
      fail([
        "an earlier setup run is still going in the guest; wait and rerun, or `vzbeam kill ",
        name,
        "`"
      ])

  defp error(:connection_lost, name),
    do:
      fail([
        "the connection to ",
        name,
        " was lost while the setup script ran; the script may still be running in the guest. ",
        "Rerunning is safe."
      ])

  defp error({:setup_failed, status}, name),
    do:
      {:error, status,
       [
         "provision: the setup script exited with status ",
         Integer.to_string(status),
         "; ",
         name,
         " is still running (`vzbeam ssh ",
         name,
         "`)\n"
       ]}

  defp error({:step_failed, what, status, out}, _name),
    do: fail(["could not ", what, " (exit ", Integer.to_string(status), "): ", out])

  defp error(:invalid_manifest, _name), do: fail(Manifest.describe_error(:invalid_manifest))

  defp error({kind, _} = reason, _name) when kind in [:unsupported_schema, :unsupported_guest],
    do: fail(Manifest.describe_error(reason))

  defp error(reason, _name), do: fail(inspect(reason))

  defp login_timeout_advice(name, major) when is_integer(major) and major < 27,
    do: [
      "Unattended setup needs a macOS 27 guest, and this one is macOS ",
      Integer.to_string(major),
      ". Finish Setup Assistant by hand:\n",
      look(name)
    ]

  defp login_timeout_advice(name, _major),
    do: [
      "To see its screen:\n",
      look(name),
      "\nIf it shows Setup Assistant, its first boot went by without the account. ",
      "Delete it (`vzbeam rm ",
      name,
      "`) and restore again."
    ]

  defp look(name), do: ["  vzbeam kill ", name, "\n  vzbeam run ", name, " --gui"]

  defp fail(message), do: {:error, 1, ["provision: ", message, "\n"]}

  @doc false
  def default_deps do
    %{
      boot: &Commands.Run.boot/1,
      stop: &Commands.Stop.run([&1]),
      ssh: &ssh/2,
      stream: &Commands.Ssh.ssh_port/1,
      leases: &Leases.read/0,
      # ASCII only: the escript renders non-ASCII codepoints as \x{...} literals.
      progress: &IO.write(:stderr, &1),
      timeout_ms: @login_timeout_ms,
      poll_ms: @poll_ms
    }
  end
end
