defmodule VzBeam.ExitCode do
  @moduledoc "Exit codes that programs may rely on. Other failures exit 1, wrong usage exits 2."

  @doc "EX_UNAVAILABLE: the limit on running macOS VMs refused `run`."
  def macos_limit, do: 69

  @doc "EX_TEMPFAIL: run.lock stayed busy. The same command can be run again as it is."
  def busy, do: 75
end
