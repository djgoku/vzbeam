defmodule VzBeam.HostVmsTest do
  use ExUnit.Case, async: true
  alias VzBeam.HostVms

  @vm "/System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"
  @identity "/System/Library/PrivateFrameworks/AppleVirtualPlatform.framework/x/com.apple.Virtualization.AppleVirtualPlatformIdentity"

  defp ps(pids) do
    lines = Enum.map_join(pids, fn pid -> "  #{pid} #{@vm}\n" end)
    {"    1 /sbin/launchd\n" <> lines <> "  900 #{@identity}\n", 0}
  end

  defp macos(pid),
    do: "p#{pid}\nf3\nn/vms/disk.img\nf4\nn/private/var/folders/x/T/AVPLocks/ab.AVPLock\n"

  defp linux(pid), do: "p#{pid}\nf3\nn/vms/linux.img\n"

  # Each ps call takes the next of `ps_results`. lsof returns `lsof_result`.
  defp deps(ps_results, lsof_result) do
    {:ok, queue} = Agent.start_link(fn -> ps_results end)
    test = self()

    cmd = fn
      "/bin/ps", ["-axww", "-o", "pid=,comm="], _ ->
        respond(Agent.get_and_update(queue, fn [head | rest] -> {head, rest} end))

      "/usr/sbin/lsof", args, _ ->
        send(test, {:lsof, args})
        respond(lsof_result)
    end

    %{cmd: cmd, os_version: fn -> {27, 0, 0} end}
  end

  defp respond(:enoent), do: :erlang.error(:enoent)
  defp respond(result), do: result

  test "another macOS than 27 is unknown before anything runs" do
    for version <- [{26, 5, 0}, {28, 0, 0}] do
      deps = %{cmd: fn _, _, _ -> flunk("ran a command") end, os_version: fn -> version end}
      assert {:unknown, reason} = HostVms.running_macos(deps)
      assert reason =~ "macOS 27"
    end
  end

  test "ps that fails or cannot run is unknown" do
    for result <- [{"", 1}, :enoent] do
      assert {:unknown, reason} = HostVms.running_macos(deps([result], {"", 0}))
      assert reason =~ "ps failed"
    end
  end

  test "no VM process is zero, and lsof is not called" do
    assert HostVms.running_macos(deps([ps([])], {"", 0})) == {:ok, 0}
    refute_received {:lsof, _}
  end

  test "counts the VMs that hold an AVPLock and no others, whatever lsof exits with" do
    for status <- [0, 1] do
      lsof = {macos(10) <> linux(11) <> macos(12), status}
      assert HostVms.running_macos(deps([ps([10, 11, 12])], lsof)) == {:ok, 2}
      assert_received {:lsof, args}
      assert args == ["-bnPwl", "-a", "-p", "10,11,12", "-d", "0-999999", "-Ffpn"]
    end
  end

  test "a VM that exited before lsof does not count" do
    deps = deps([ps([10, 11]), ps([10])], {macos(10), 1})
    assert HostVms.running_macos(deps) == {:ok, 1}
  end

  test "a VM that hides its files and is still there is unknown" do
    for hidden <- ["", "p11\n"] do
      deps = deps([ps([10, 11]), ps([10, 11])], {macos(10) <> hidden, 1})
      assert {:unknown, reason} = HostVms.running_macos(deps)
      assert reason =~ "another user"
    end
  end

  test "a second ps that fails is unknown" do
    assert {:unknown, _} = HostVms.running_macos(deps([ps([10]), {"", 1}], {"", 1}))
  end

  test "lsof that cannot run is unknown" do
    assert {:unknown, reason} = HostVms.running_macos(deps([ps([10])], :enoent))
    assert reason =~ "lsof could not run"
  end
end
