# Unattended macOS

A user goes from a restore image to a stopped, ready-to-clone macOS VM with one command and no clicks:
restore, first boot with an account, SSH key, passwordless sudo, setup script, shutdown.

## Sub-features

- `config-check` rejects an account macOS will not accept, before the long restore.
- `restore` installs macOS from the image.
- `first-boot` creates the account.
- `setup` runs the user's script in the guest and shows its output.

## How to get to it (user POV)

- `vzbeam new <name> --config FILE`. `examples/macos-dev/` is the documented starting point.

## Driving it with verify.sh

Preconditions: about 60 GB free, one free macOS slot, and an image listed as `local` by
`$V vzb images`.

- **Bad account.** Run `$V full <build-id>`. Its first step uses the name `daemon`; `new` exits 2
  within seconds and creates nothing.
- **Image to base.** The same run then restores, provisions, and stops the VM. `new` exits 0, `ls`
  shows `stopped`, the account name is stored, and no `provision.json` is left.
- **The base works.** The same run clones it for `quick` and `recovery`, so SSH, sudo, and the setup
  script are proven on a VM no person has touched.
- **The documented example** (*by hand*, needs the network). Copy `examples/macos-dev/`, set the image,
  and run `$V vzb new verify-manual-ex --config base.json`. In a clone, `xcode-select -p` and
  `mise --version` succeed over `ssh`. In both `ssh <name> -- cmd` and an interactive shell, a tool installed
  with mise comes before Apple's: after `mise use -g jq`, `zsh -lic 'command -v jq'` prints a mise path.

## Gotchas

- Host and guest must both be macOS 27 or later.
- The account is only read on the first boot after a restore. A VM that has booted once without it
  shows Setup Assistant; delete it and restore again. Cloning an unbooted restore saves the restore.
- The guest never says it is ready. A successful login is the only signal.
