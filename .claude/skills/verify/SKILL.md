---
name: verify
description: Drive the real vzbeam CLI against real macOS VMs and capture proof. Use after changing vzbeam's lifecycle, SSH, sharing, provisioning, or Swift sidecar code, before a release, or when asked to verify vzbeam works. Needs an Apple silicon Mac on macOS 27; does not work inside a VM.
---

# Verify vzbeam

vzbeam is a CLI. Its users type `vzbeam new`, `run`, `ssh`, `stop`. `mix test` fakes the guest, so it
cannot see a broken boot, login, or shutdown. This skill runs the real commands on throwaway VMs.

Run everything from the repository root:

```sh
V=.claude/skills/verify/verify.sh
$V build           # about 15 s warm, longer the first time
$V doctor          # read-only
$V vzb ls          # pick a base: stopped, macOS 27, made with `new --config`
$V quick <base>    # about 1 minute
$V recovery <base> # about 1.5 minutes
```

With mise, `mise run verify <command>` is the same script, for example `mise run verify quick <base>`.

## Pick the level

| You changed | Run |
| --- | --- |
| Anything a VM's lifecycle, SSH, or sharing depends on | `quick <base>` |
| `provision`, setup scripts, or signal handling | `quick <base>` and `recovery <base>` |
| `new`, restore, first boot, `check-provision`, or a release is next | `full <build-id>` |
| The Swift sidecar | `quick <base>`, and `vzcheck` as below |
| Only parsing or output text | `mix test` is enough |

`full` restores an image with `new --config`, then runs `quick` and `recovery` on the result. It needs
no base, about 60 GB free, and several minutes. Get a build id whose status is `local` from
`$V vzb images`; any other build downloads more than 20 GB first. Run `full` in the background.

`vzcheck` validates VM configurations without starting one. The task builds and signs it, and
ends with `ALL CHECKS PASS`:

```sh
mise run vzcheck
```

## Launch

There is no server. `build` compiles this checkout into `$VZBEAM_HOME/.verify/build`. It never
touches `$VZBEAM_HOME/bin/vz`, which other vzbeam builds on the Mac share. `$V vzb <args>` runs that
build by hand. A VM is ready when `$V vzb ssh <name> -- true` exits 0; `run` returns before that.

`$VZBEAM_HOME` is the user's real home, because a clone must sit on the same volume as its base.
Isolation is by name: a run only creates and deletes VMs called `verify-<time>-<pid>-*`.

## Doctor

`doctor` checks the host, free space, that the build matches the checkout, and that one of the two
macOS VM slots is free. Every journey runs it first and stops if it fails.

macOS runs at most two macOS VMs at once. Each journey uses one slot at a time. If both are taken,
ask the user which VM to stop. Never stop a VM you did not start. `doctor` cannot see VMs run by
other apps, or from another `$VZBEAM_HOME`; `run` then exits 69 with `macOS VM limit reached`.

## Drive

Read [features/README.md](features/README.md), then the file for the feature you changed. For a
behavior the journeys lack, add a step to `verify.sh` rather than checking it once by hand. For a
one-off look, name your clone `verify-manual-<something>` and delete it yourself:

```sh
$V vzb new verify-manual-x <base> && $V vzb run verify-manual-x
$V vzb ssh verify-manual-x -- sw_vers
$V vzb stop verify-manual-x && $V vzb rm verify-manual-x
```

## Evidence

`$VZBEAM_HOME/.verify/runs/<run-id>/transcript.log` holds each command, its output, exit code, and
time, plus the commit and build. The last line is `PASS` or `FAIL`. Quote it in your report.

- Check the effect, not only the exit code: the VM's status in `ls`, the file on the other side of
  the share, the log the setup script wrote.
- A run fails if the account password reaches the transcript.
- Report what you did not run. `quick` does not prove first boot; only `full` does.

## Cleanup

Each run deletes its own VMs when it ends, on failure and Ctrl-C too, and keeps the evidence. If the
script itself was killed, `doctor` lists the leftovers. Delete them with `$V cleanup <run-id>`, after
making sure that run is not still going. Never kill `vz` by process name: that hits the user's VMs.

To look at a failure, read the transcript, then repeat its last command on a `verify-manual-` clone.
