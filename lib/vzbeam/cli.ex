defmodule VzBeam.CLI do
  @moduledoc "Entry point: parse argv, dispatch to a verb, return {:ok|:error}."

  # Baked in at compile time: works for both the escript (app: nil) and the
  # Burrito release, where Application.spec/2 is unreliable.
  @version Mix.Project.config()[:version]
  @repo_url "https://github.com/djgoku/vzbeam"
  @version_line "vzbeam #{@version} - #{@repo_url}"

  # Sizing defaults surface in help text; pull them from the single source.
  @d VzBeam.Defaults.values()

  @usage """
  #{@version_line}

  Usage: vzbeam <command> [args]
         vzbeam help <command>   detailed help (same as: vzbeam <command> --help)

  Images:
    fetch <latest|PATH|URL|BUILD>  download/cache a restore image
    images                       list restore images (cached + what Apple offers)

  Bundles:
    new <name> --image <latest|PATH|URL|BUILD>  restore a fresh base
    new <name> --iso PATH      install OpenBSD interactively from a local ISO
    new <name> --config FILE     restore macOS and set it up unattended
    new <name> <base>            clone a stopped base (CoW)
    provision <name> --config FILE  set up a restored macOS bundle, or resume
    set <name> [--cpu N] [--mem-gb M] [--disk-gb G]  change a stopped VM
    rm <name>                    delete a stopped bundle

  Lifecycle:
    run <name> [--gui|--headless] [--resolution WxH] [--share <tag>=/host/path] [--iso [PATH]]
                                 boot a VM (detached; --iso is OpenBSD recovery)
    stop <name>                  graceful guest shutdown over SSH
    kill <name>                  force power-off (SIGTERM, then SIGKILL)
    ssh <name> [-- cmd...]       ssh into a VM (interactive or one-shot)

  Inspect:
    ls [--json]                  list VM bundles (--json: for programs)
    ip <name>                    print a VM's IP (from DHCP leases)
    displays                     show host display(s) + suggested --resolution values
  """

  @spec_help """
  An image <spec> is one of:
    latest    Apple's latest supported restore image
    PATH      a local .ipsw file
    URL       an https:// URL to an .ipsw (downloaded with a progress bar, cached)
    BUILD     a cached build id from `vzbeam images` (e.g. 26A5368g, case-insensitive)
  """

  @help %{
    "fetch" => """
    Usage: vzbeam fetch <latest|PATH|URL|BUILD>

    Download a macOS restore image into the cache. Every spec resolves to a
    cache entry keyed by its build, so re-fetching the same image is a no-op
    and the disk is never duplicated. An uncached BUILD is resolved through
    Apple's IPSW catalog (the remote rows of `vzbeam images`) and downloaded.

    #{@spec_help}\
    """,
    "images" => """
    Usage: vzbeam images

    One table of restore images. STATUS says where each lives:
      local    in the cache -- usable by `new --image <BUILD>` right away
      remote   offered by Apple (its IPSW catalog on mesu.apple.com) but not
               cached yet -- download with `fetch <BUILD>`

    Apple only offers builds it still signs -- the same set a VM can be
    restored from -- so the remote rows are the full fetchable menu. If the
    catalog is unreachable (offline), cached images are listed with a note.
    """,
    "new" => """
    Usage: vzbeam new <name> --image <latest|PATH|URL|BUILD>   restore a fresh base
           vzbeam new <name> --iso PATH                        install OpenBSD interactively
           vzbeam new <name> --config FILE                     restore macOS, set it up
           vzbeam new <name> <base>                            clone a stopped base (CoW)

    Sizing flags (all forms):
      --cpu N       CPU count       (default #{@d.cpu}; a clone inherits its base)
      --mem-gb M    memory in GiB   (default #{@d.mem_gb}; a clone inherits its base)
      --disk-gb G   disk in GiB     (default #{@d.disk_gb}; sparse, so unused space costs
                    nothing on the host. An installer uses the full size. A clone
                    only grows past its base; see `vzbeam help set`.)

    --config FILE restores a base and then runs `provision` on it (see
    `vzbeam help provision` for the file). --cpu, --mem-gb, --disk-gb and --image
    override the file. Needs a macOS 27 host and image. An account that macOS
    would reject is reported before the restore. If setup fails after the
    restore, the bundle is kept and the command to resume is printed.

    OpenBSD install flags:
      --ssh-user USER       SSH user to store for this bundle (default #{@d.ssh_user})
      --resolution WxH      installer window resolution (default #{@d.resolution})

    --iso accepts a local regular file only. vzbeam retains it in a content-addressed
    ISO cache but does not verify OpenBSD signatures; verify the release SHA256 and
    signatures yourself. Installation is interactive: create the selected SSH user,
    enable sshd, and finish the installer with `halt -p`. The command completes only after
    guest power-off. OpenBSD 7.9+ ARM64 media is supported.

    --image remains the macOS IPSW restore form:

    #{@spec_help}
    Exit code 75 means busy: another vzbeam command held the host lock for 10
    seconds, and you can run the same command again. Two cases exit 1 instead,
    because a rerun would not work: a finished restore or install that could not
    be saved (the message says what to do), and a --config setup that stops after
    the restore (resume it with `vzbeam provision`). If the setup script fails,
    the exit code is the script's status.
    """,
    "provision" => """
    Usage: vzbeam provision <name> --config FILE

    Take a restored macOS bundle to a stopped base that is ready to clone, with no
    clicks: boot it, create the user (in place of Setup Assistant), install vzbeam's
    SSH key, grant the user passwordless sudo, run the setup script, shut down.
    Safe to rerun after any failure. `new <name> --config FILE` does the restore
    and this. Needs a macOS 27 host and guest.

    A bundle with no stored SSH user (from `new --image`) takes the one in FILE
    once that user has logged in. A different stored user is refused.

    FILE is JSON. "image" and "user.password" are required:

      {
        "image": "latest", "cpu": #{@d.cpu}, "memGb": #{@d.mem_gb}, "diskGb": #{@d.disk_gb},
        "user": {"name": "#{@d.ssh_user}", "fullName": "Admin", "password": "admin",
                 "autoLogin": true},
        "setup": "setup.sh"
      }

    "setup" and a local "image" are relative to FILE. The script runs in the guest
    as the user, and the VM stays running if it fails. "provision" ignores "image"
    and the sizes.

    The script keeps running in the guest if vzbeam is interrupted. A rerun then
    says so: wait and rerun, or `vzbeam kill <name>`. The guest's copy of the
    script is removed after success and kept after a failure.

    The password is plain text in FILE and the user gets passwordless sudo: use it
    for disposable guests only.

    Exit code 75 means busy: another vzbeam command held the host lock for 10
    seconds at the boot, and you can run the same command again. If the setup
    script fails, the exit code is the script's status.
    """,
    "set" => """
    Usage: vzbeam set <name> [--cpu N] [--mem-gb M] [--disk-gb G]

    Change a stopped VM's sizing. At least one flag is required.
      --cpu N       CPU count
      --mem-gb M    memory in GiB
      --disk-gb G   grow the disk image to G GiB (shrinking is refused: it
                    would truncate the guest's APFS container)

    For macOS, growing an existing VM cannot extend the guest's ROOT volume:
    recoveryOS sits right behind it and SIP protects that partition, so the
    added space is only usable as a new APFS volume inside the guest. For a
    full-size root volume, size the disk at restore time instead:
      vzbeam new <name> --image <spec> --disk-gb G

    For OpenBSD, growth leaves unallocated guest space. Use OpenBSD disk and
    filesystem tools inside the guest to partition and grow into it.
    """,
    "rm" => """
    Usage: vzbeam rm <name>

    Delete a stopped bundle. Refuses if the VM is running; stop or kill it first.
    """,
    "run" => """
    Usage: vzbeam run <name> [--gui|--headless] [--resolution WxH] [--share <tag>=/host/path]
           vzbeam run <name> --iso [PATH]

    Boot a VM detached; the CLI returns once the VM is up.
      --gui                    open a window
      --headless               no window (the default)
      --resolution WxH         GUI resolution (default #{@d.resolution}; see `vzbeam displays`)
      --iso [PATH]             OpenBSD recovery media; implies --gui and conflicts
                               with --headless. With no PATH, use the bundle's cached
                               installer ISO. With PATH, attach that local ISO for
                               this run only, without caching or changing its stored
                               media reference. Recovery requires macOS 15 or newer.
      --share <tag>=/host/path share a host dir into the guest via VirtioFS. <tag> is a
                               name you choose (<= 36 bytes, no '='), not a keyword: it
                               is the handle the guest mounts by, and the host path is
                               never visible inside the guest. Mount it yourself, e.g.

                                 host:  vzbeam run dev --share apps=/Volumes/SSD/apps
                                 guest: mkdir -p apps && mount_virtiofs apps apps

                               The share lasts only as long as this run -- it is not
                               saved in the bundle, so pass --share on every boot -- and
                               the guest-side mount does not survive a guest reboot.
                               VirtioFS also has no fsync barrier: plain fsync(2) works,
                               but the fcntl behind Erlang's file:sync returns ENOTTY --
                               which breaks `mix deps.get` when HEX_HOME is inside the
                               share -- so keep Hex/Mix homes on the guest's own disk.

    OpenBSD does not support vzbeam's --share path. Recovery media is attached
    read-only, remains attached across guest reboots during that invocation, and
    is detached on the next normal run.

    Exit codes:
      0   the VM is up
      2   wrong usage
      69  the limit on running macOS VMs is reached, and nothing was started.
          macOS allows two on a Mac and counts those of other apps and other
          vzbeam homes. Stop one and retry.
      75  busy: another vzbeam command held the host lock for 10 seconds.
          Run the same command again.
      1   every other failure
    """,
    "stop" => """
    Usage: vzbeam stop <name>

    Graceful guest shutdown over SSH, then waits for the VM process to exit.
      macOS:   sudo -n shutdown -h now
      OpenBSD: doas -n /sbin/shutdown -p now

    The guest must allow its stored SSH user to run the matching command without
    a password. If that narrow rule is not configured, use `vzbeam kill <name>`.
    """,
    "kill" => """
    Usage: vzbeam kill <name>

    Force power-off: SIGTERM to the VM's vz run pid (the sidecar traps it and
    stops the VM), SIGKILL as a last resort.
    """,
    "ssh" => """
    Usage: vzbeam ssh <name> [-- cmd...]

    SSH into the VM with vzbeam's generated key and the bundle's stored SSH user
    (default "#{@d.ssh_user}"). With no command: an interactive shell. After `--`:
    run a one-shot command, e.g.
      vzbeam ssh dev -- sw_vers
    """,
    "ls" => """
    Usage: vzbeam ls [--json]

    Table of bundles: NAME, STATUS, BASE, OS, IP, CPU, MEM, DISK. DISK is the
    provisioned (sparse) size of disk.img; actual host usage can be smaller.

    --json prints one JSON object for programs. New fields may come, so ignore
    the ones you do not know.

      hostMacOSVMs.running        integer. Running macOS VMs on the whole Mac, of
                                  any app that uses Virtualization.framework.
                                  null if vzbeam cannot count them: on a macOS
                                  other than 27, when the VM of another user
                                  runs, when ps or lsof fails, or for a moment
                                  while a VM stops.
      hostMacOSVMs.unknownReason  string. Why running is null. null when running
                                  is a number.
      vms                         array, one object for each bundle of this home.
                                  Empty if the home does not exist.
        name                      string.
        status                    string, "running" or "stopped".
        base                      string. The bundle it was cloned from. null if
                                  it is not a clone.
        guestOS                   string, "macos" or "openbsd". null if
                                  config.json cannot be used.
        osVersion                 string, for example "27.2.0". null if unknown.
        ip                        string. The last DHCP lease, so a stopped VM can
                                  have one. null if there is no lease.
        cpuCount                  integer. null if unknown.
        memoryBytes               integer. null if unknown.

    A field is also null if config.json has no value of the right type for it, or
    cannot be used. name and status are never null.

    The count is a snapshot. Only `vzbeam run` decides whether a VM can start.
    If the home exists but cannot be listed, the exit code is 1.
    """,
    "ip" => """
    Usage: vzbeam ip <name>

    Print a VM's IP, resolved from the host's DHCP leases (bridge100). Errors
    if the VM has no lease yet.
    """,
    "displays" => """
    Usage: vzbeam displays

    Show the host display(s) and suggested --resolution values for `vzbeam run`.
    """
  }

  @spec main([String.t()]) :: no_return
  def main(argv) do
    case run(argv) do
      {:ok, out} ->
        IO.write(out)

      {:error, code, out} ->
        IO.write(:stderr, out)
        System.halt(code)
    end
  end

  @spec run([String.t()]) :: {:ok, iodata} | {:error, non_neg_integer, iodata}
  def run([]), do: {:error, 2, @usage}
  def run(["--help"]), do: {:ok, @usage}
  def run(["help"]), do: {:ok, @usage}
  def run(["help", verb]), do: verb_help(verb)
  def run([verb, "--help"]) when is_map_key(@help, verb), do: {:ok, @help[verb]}
  def run(["version"]), do: {:ok, @version_line <> "\n"}
  def run(["--version"]), do: {:ok, @version_line <> "\n"}
  def run(["-v"]), do: {:ok, @version_line <> "\n"}
  def run(["ip" | rest]), do: VzBeam.Commands.Ip.run(rest)
  def run(["ls" | rest]), do: VzBeam.Commands.Ls.run(rest)
  def run(["fetch" | rest]), do: VzBeam.Commands.Fetch.run(rest)
  def run(["images" | rest]), do: VzBeam.Commands.Images.run(rest)
  def run(["new" | rest]), do: VzBeam.Commands.New.run(rest)
  def run(["provision" | rest]), do: VzBeam.Commands.Provision.run(rest)
  def run(["rm" | rest]), do: VzBeam.Commands.Rm.run(rest)
  def run(["set" | rest]), do: VzBeam.Commands.Set.run(rest)
  def run(["run" | rest]), do: VzBeam.Commands.Run.run(rest)
  def run(["stop" | rest]), do: VzBeam.Commands.Stop.run(rest)
  def run(["kill" | rest]), do: VzBeam.Commands.Kill.run(rest)
  def run(["ssh" | rest]), do: VzBeam.Commands.Ssh.run(rest)
  def run(["displays" | rest]), do: VzBeam.Commands.Displays.run(rest)
  def run([verb | _]), do: {:error, 2, ["unknown command: ", verb, "\n", @usage]}

  defp verb_help(verb) do
    case @help do
      %{^verb => text} -> {:ok, text}
      _ -> {:error, 2, ["no help for: ", verb, "\n", @usage]}
    end
  end
end
