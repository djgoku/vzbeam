# Shared folder

A user gives the guest a folder of the host, to build code that lives on the host.

## Sub-features

- `share-read` shows host files in the guest.
- `share-write` shows the guest's writes on the host.

## How to get to it (user POV)

- `vzbeam run <name> --share <tag>=/host/path`, then `mount_virtiofs <tag> <dir>` in the guest.

## Driving it with verify.sh

Preconditions: a base, and one free macOS slot.

- **Both directions.** Run `$V quick <base>`. The guest prints `from-host` from a host file, then
  writes `guest.txt`. The host reads `from-guest` from it.
- **Bad path** (*by hand*). `$V vzb run <name> --share src=/no/such/dir` exits 2 and starts no VM.

## Gotchas

- The share is writable. Share a scratch folder, never the user's source.
- The guest does not mount it by itself, and the mount is gone after a reboot.
- OpenBSD guests do not support it.
