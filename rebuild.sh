#!/usr/bin/env bash
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ln -sfn "$DIR" ~/.dotfiles
if command -v darwin-rebuild >/dev/null 2>&1; then
  exec sudo darwin-rebuild switch --flake ~/.dotfiles#mac
else
  # First build hasn't finished yet, so darwin-rebuild isn't installed: run it via nix.
  NIX_BIN="$(command -v nix || echo /nix/var/nix/profiles/default/bin/nix)"
  exec sudo "$NIX_BIN" run github:nix-darwin/nix-darwin/nix-darwin-26.05#darwin-rebuild -- \
    switch --flake ~/.dotfiles#mac
fi
