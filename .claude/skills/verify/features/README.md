# vzbeam feature map

What a user can do with vzbeam, how to drive it, and what proves it works. Read this before driving,
then open the matching file.

## Preconditions

- `verify.sh build` has run on this checkout, and `verify.sh doctor` shows no `FAIL`.
- `quick` and `recovery` need a base: a stopped macOS 27 VM made with `vzbeam new <name> --config FILE`.

## Conventions

- `$V` is `.claude/skills/verify/verify.sh`, run from the repository root.
- `$V vzb <args>` is the user's `vzbeam <args>`.
- A mapped step names the journey that covers it. Steps marked *by hand* are in no journey yet; say
  so in your report if you skip them.

## Features

| Feature | Journey |
| --- | --- |
| [VM lifecycle](./lifecycle.md): clone, resize, run, SSH, stop, kill, delete | `quick`, `recovery` |
| [Shared folder](./share.md) | `quick` |
| [Unattended macOS](./unattended.md): `new --config` | `full` |
| [Setup reruns and recovery](./recovery.md): `provision` | `quick`, `recovery` |

## Not mapped

`run --gui`, `fetch` downloads, `new --image` alone, and OpenBSD guests (see `docs/openbsd.md`). The
real `examples/macos-dev/setup.sh` is not in a journey either: it downloads the Command Line Tools.
The packaged release binary is checked by `mise run build` in CI, not here; journeys use the escript.

## Adding a feature

One file per feature, with an H1, one paragraph, and four H2s: `Sub-features`, `How to get to it
(user POV)`, `Driving it with verify.sh`, `Gotchas`. Leave implementation details out.
