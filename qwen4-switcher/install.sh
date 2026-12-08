#!/bin/bash
set -euo pipefail

if [[ $# != 1 || ! -x "$1" || ! -f "$1" ]]; then
  echo 'Usage: install.sh /path/to/built/QwenSwitcher' >&2
  exit 2
fi

source_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
applications="$HOME/Applications"
agents="$HOME/Library/LaunchAgents"
app="$applications/Qwen4 Switcher.app"
label=local.qwen4.switcher
agent="$agents/$label.plist"
domain="gui/$(/usr/bin/id -u)"

/bin/launchctl print "$domain" >/dev/null
mkdir -p "$applications" "$agents"
if [[ -e "$app" || -L "$app" || -e "$agent" || -L "$agent" ]] || /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
  echo 'The switcher app or its login agent already exists. Uninstall the previous copy before reinstalling.' >&2
  exit 1
fi
journal="$HOME/Library/Application Support/Qwen4 Switcher/transaction.json"
if [[ -e "$journal" || -L "$journal" ]]; then
  echo 'A switch is pending recovery. See manual recovery in the README before reinstalling.' >&2
  exit 1
fi

stage_app=$(mktemp -d "$applications/.qwen4-switcher.XXXXXXXX")
stage_agent=
app_installed=0
agent_installed=0
cleanup() {
  status=$?
  if (( status != 0 )); then
    if (( agent_installed )); then
      /bin/launchctl bootout "$domain/$label" >/dev/null 2>&1 || true
      rm -f "$agent"
    fi
    if (( app_installed )); then rm -rf "$app"; fi
  fi
  rm -rf "$stage_app"
  if [[ -n "$stage_agent" ]]; then rm -f "$stage_agent"; fi
}
trap cleanup EXIT
stage_agent=$(mktemp "$agents/.qwen4-switcher.XXXXXXXX")

mkdir -p "$stage_app/Contents/MacOS"
install -m 755 "$1" "$stage_app/Contents/MacOS/QwenSwitcher"
install -m 644 "$source_dir/Info.plist" "$stage_app/Contents/Info.plist"
/usr/bin/plutil -create xml1 "$stage_agent"
/usr/bin/plutil -insert Label -string "$label" "$stage_agent"
/usr/bin/plutil -insert RunAtLoad -bool YES "$stage_agent"
/usr/bin/plutil -insert LimitLoadToSessionType -string Aqua "$stage_agent"
/usr/bin/plutil -insert ProgramArguments -array "$stage_agent"
/usr/bin/plutil -insert ProgramArguments.0 -string "$app/Contents/MacOS/QwenSwitcher" "$stage_agent"

mkdir "$app"
app_installed=1
mv "$stage_app/Contents" "$app/Contents"
ln "$stage_agent" "$agent"
agent_installed=1
/bin/launchctl enable "$domain/$label"
/bin/launchctl bootstrap "$domain" "$agent"
printf 'Installed Qwen4 Switcher and bootstrapped its GUI login agent.\n'
