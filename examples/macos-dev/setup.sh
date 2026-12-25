#!/bin/bash
# Runs in the guest as the configured user. Safe to run again.
set -euo pipefail

sudo pmset -a sleep 0 displaysleep 0 disksleep 0

if ! xcode-select -p >/dev/null 2>&1; then
  # While this file exists, softwareupdate offers the Command Line Tools.
  marker=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
  touch "$marker"
  trap 'rm -f "$marker"' EXIT
  label="$(softwareupdate -l | sed -n 's/^\* Label: \(Command Line Tools.*\)$/\1/p' | sort -V | tail -n 1)"
  if [ -z "$label" ]; then
    echo "softwareupdate offers no Command Line Tools" >&2
    exit 1
  fi
  sudo softwareupdate -i "$label" --verbose
  xcode-select -p
fi

if [ ! -x "$HOME/.local/bin/mise" ]; then
  curl -fsSL https://mise.run | sh
fi

add_line() { # add_line <file> <line>
  grep -qxF "$2" "$1" 2>/dev/null || printf '%s\n' "$2" >>"$1"
}

# Shims serve `ssh host command`, which reads only .zshenv. In a login shell /etc/zprofile
# then puts the system directories first, so interactive shells activate mise after it.
# shellcheck disable=SC2016 # the guest's shell expands these
add_line "$HOME/.zshenv" 'export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH"'
# shellcheck disable=SC2016
add_line "$HOME/.zshrc" 'eval "$("$HOME/.local/bin/mise" activate zsh)"'
