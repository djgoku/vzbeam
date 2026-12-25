# Setup reruns and recovery

A user edits their setup script and applies it again, or picks up after a failed or interrupted setup,
without another restore.

## Sub-features

- `rerun` runs the setup script again on a VM that is already set up.
- `setup-fails` reports the script's exit status and leaves the VM running to look at.
- `interrupt` survives Ctrl-C during the script.
- `no-overlap` refuses to start a second setup while the first still runs.

## How to get to it (user POV)

- `vzbeam provision <name> --config FILE`. `new --config` prints this command when its setup fails.

## Driving it with verify.sh

Preconditions: a base, and one free macOS slot.

- **Rerun.** Run `$V quick <base>`. `provision` exits 0, the VM is stopped, the script ran once, and
  no setup file is left in the guest.
- **Failing script.** Run `$V recovery <base>`. `provision` exits 7, the script's own status, and the
  VM is still running.
- **Ctrl-C.** The same run presses Ctrl-C in a pseudo-terminal while the script sleeps. vzbeam ends,
  and no `provision.json`, which holds the password, is left.
- **No overlap.** An immediate rerun exits 1 with `an earlier setup run is still going`. Once the
  first script ends, a rerun exits 0. The guest log reads `start end start end`.

## Gotchas

- Ctrl-C ends vzbeam, not the script in the guest.
- Scripts run again from the top, so they must be safe to repeat.
- The config's user must match the VM's. The password is only used until the SSH key works.
