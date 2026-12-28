# VM lifecycle

A user clones a base in about a second, sizes the clone, boots it, works in it over SSH, shuts it
down, and deletes it.

## Sub-features

- `clone` copies a stopped base without using its disk space again.
- `set` changes CPU and memory of a stopped VM.
- `run` boots in the background and returns once the VM has started.
- `ssh` opens a shell, or runs one command and passes on its exit status.
- `stop` shuts the guest down cleanly. `kill` powers it off.
- `rm` deletes a stopped VM.
- `ls` shows each VM's state.

## How to get to it (user POV)

- `vzbeam new <name> <base>`, then `set`, `run`, `ssh`, `stop` or `kill`, `rm`, and `ls`.

## Driving it with verify.sh

Preconditions: a base, and one free macOS slot.

- **Clone, resize, boot, SSH, stop, delete.** Run `$V quick <base>`. The guest reports macOS, four
  CPUs, and `root` from `sudo -n whoami`. `ssh -- 'exit 7'` exits 7. `ls` goes from `running` to
  `stopped`, and the VM's folder is gone after `rm`.
- **Kill.** Run `$V recovery <base>`. After `kill`, `ls` shows `stopped`.
- **Interactive shell** (*by hand*). Run `$V vzb ssh <name>` in a terminal. A guest prompt appears.
- **Third VM** (*by hand*). With two macOS VMs running, `run` exits 69 with `macOS VM limit reached`. This takes
  both slots, so ask the user first.

## Gotchas

- `run` returns before the guest accepts SSH. Poll `ssh <name> -- true`; do not sleep.
- `ls` can show an IP for a stopped VM. It is the last DHCP lease, not a sign of life.
- Use vzbeam's `ssh` command. An `ssh` from conda or mise fails with `No route to host`.
