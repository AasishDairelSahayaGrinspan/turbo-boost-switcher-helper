#!/bin/bash
#
# Removes everything install.sh added and puts the app back to normal.
#
set -uo pipefail

BIN="/Applications/Turbo Boost Switcher.app/Contents/MacOS/Turbo Boost Switcher"
LABEL="local.tbswitcher.root"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SUDOERS_FILE="/etc/sudoers.d/tbswitcher"
MARK_BEGIN="# >>> tbswitcher root launch >>>"
MARK_END="# <<< tbswitcher root launch <<<"

die() { echo "ERROR: $*" >&2; exit 1; }

sudo -v || die "could not get admin rights"

echo "==> Stopping the root-launched copy."
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1
sudo pkill -f "$BIN" 2>/dev/null
sleep 1
rm -f "$AGENT"

echo "==> Removing the passwordless sudo rule."
sudo rm -f "$SUDOERS_FILE"

if sudo grep -qF "$MARK_BEGIN" /etc/sudoers 2>/dev/null; then
  tmp="$(mktemp)"
  sudo awk -v b="$MARK_BEGIN" -v e="$MARK_END" '
    $0 == b {skip=1}
    skip != 1 {print}
    $0 == e {skip=0}
  ' /etc/sudoers > "$tmp"
  sudo visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "refusing to write an invalid /etc/sudoers"; }
  sudo install -m 0440 -o root -g wheel "$tmp" /etc/sudoers
  rm -f "$tmp"
  echo "    cleaned /etc/sudoers"
fi

echo "==> Restoring the normal login item."
osascript -e 'tell application "System Events" to make login item at end with properties {path:"/Applications/Turbo Boost Switcher.app", hidden:false}' >/dev/null 2>&1 \
  && echo "    added back to Open at Login" \
  || echo "    (tick 'Open at Login' in the app menu manually)"

echo
echo "Done. The app is back to its normal (free) behaviour and will ask"
echo "for the admin password again when it needs to load/unload the kext."
