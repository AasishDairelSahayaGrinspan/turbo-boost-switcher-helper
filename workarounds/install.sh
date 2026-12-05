#!/bin/bash
#
# Turbo Boost Switcher (free) - silent root launcher
#
# Why this exists:
#   The free version loads/unloads the DisableTurboBoost kernel extension with
#   AuthorizationExecuteWithPrivileges(). macOS only caches that authorization
#   for one login session, so every login (and after some sleep/wake cycles)
#   the app has to ask for your admin password again.
#
# What this does:
#   Starts the same app as root at login (the author's own recommended
#   workaround). A root process already owns the needed rights, so the
#   authorization dialog never appears - while every app feature keeps working.
#
# Run with:  bash install.sh
# Undo with: bash uninstall.sh
#
set -uo pipefail

APP="/Applications/Turbo Boost Switcher.app"
BIN="$APP/Contents/MacOS/Turbo Boost Switcher"
DOMAIN="rugarciap.com.Turbo-Boost-Switcher"
LABEL="local.tbswitcher.root"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
SUDOERS_FILE="/etc/sudoers.d/tbswitcher"
ME="$(id -un)"
MARK_BEGIN="# >>> tbswitcher root launch >>>"
MARK_END="# <<< tbswitcher root launch <<<"

die() { echo "ERROR: $*" >&2; exit 1; }

[ -x "$BIN" ] || die "Turbo Boost Switcher not found at: $BIN"

echo "==> Requesting admin rights (asks once, here in the terminal)."
sudo -v || die "could not get admin rights"

# ---------------------------------------------------------------- 1. stop app
echo "==> Stopping the currently running copy."
osascript -e 'tell application "Turbo Boost Switcher" to quit' >/dev/null 2>&1
sleep 1
sudo pkill -f "$BIN" 2>/dev/null
sleep 1

# ------------------------------------- 2. drop the plain (non-root) login item
# Otherwise macOS would start a second, unprivileged copy that still prompts.
osascript -e 'tell application "System Events" to delete login item "Turbo Boost Switcher"' >/dev/null 2>&1 \
  && echo "    removed old login item" \
  || echo "    (no old login item to remove)"

# ------------------------------- 3. let exactly this binary run as root, no pw
esc="$(printf '%s' "$BIN" | sed 's/ /\\ /g')"
rule="$ME ALL=(root) NOPASSWD: $esc"
tmp="$(mktemp)"
printf '%s\n' "$rule" > "$tmp"
sudo visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "generated sudoers rule is invalid"; }
sudo install -m 0440 -o root -g wheel "$tmp" "$SUDOERS_FILE" || { rm -f "$tmp"; die "could not install sudoers rule"; }
rm -f "$tmp"
echo "    rule installed in $SUDOERS_FILE"

# -------------------------- 4. carry the current settings over to root's prefs
# A root process reads its preferences from /var/root, so copy them once to
# keep "Disable TB at Launch", hotkeys, sensor settings, etc.
mkdir -p "$HOME/Library/Logs"
if [ -f "$HOME/Library/Preferences/$DOMAIN.plist" ]; then
  sudo mkdir -p /var/root/Library/Preferences
  sudo cp -f "$HOME/Library/Preferences/$DOMAIN.plist" "/var/root/Library/Preferences/$DOMAIN.plist"
  sudo chown root:wheel "/var/root/Library/Preferences/$DOMAIN.plist"
  echo "    settings copied to the root account"
fi

# --------------------------------------------- 5. start the app as root at login
cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/bin/sudo</string>
		<string>-n</string>
		<string>$BIN</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>StandardOutPath</key>
	<string>$HOME/Library/Logs/tbswitcher-root.log</string>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/tbswitcher-root.log</string>
</dict>
</plist>
PLIST

launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1
launchctl bootstrap "gui/$(id -u)" "$AGENT" || die "could not load LaunchAgent"
sleep 3

# ----------------------------------------------------------------- 6. verify
# End-to-end check: is the app that actually started owned by root?
check_owner() {
  local pid owner
  pid="$(pgrep -f "$BIN" | head -1)"
  [ -z "$pid" ] && return 1
  owner="$(ps -o user= -p "$pid" | tr -d ' ')"
  [ "$owner" = "root" ]
}

if ! check_owner; then
  # /etc/sudoers.d is not read on every macOS version - fall back to sudoers.
  echo "==> Not starting as root yet, adding the rule to /etc/sudoers instead."
  tmp="$(mktemp)"
  {
    sudo cat /etc/sudoers
    printf '\n%s\n%s\n%s\n' "$MARK_BEGIN" "$rule" "$MARK_END"
  } > "$tmp" || { rm -f "$tmp"; die "could not read /etc/sudoers"; }
  sudo visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; die "patched /etc/sudoers would be invalid, aborted"; }
  sudo cp -p /etc/sudoers "/etc/sudoers.backup.$(date +%Y%m%d%H%M%S)"
  sudo install -m 0440 -o root -g wheel "$tmp" /etc/sudoers || { rm -f "$tmp"; die "could not update /etc/sudoers"; }
  rm -f "$tmp"

  sudo pkill -f "$BIN" 2>/dev/null
  launchctl kickstart -k "gui/$(id -u)/$LABEL" >/dev/null 2>&1
  sleep 3
fi

pid="$(pgrep -f "$BIN" | head -1)"
if [ -n "$pid" ]; then
  owner="$(ps -o user= -p "$pid" | tr -d ' ')"
  echo "==> App running as: $owner (pid $pid)"
  if [ "$owner" != "root" ]; then
    echo "    Could not get it running as root. Log: ~/Library/Logs/tbswitcher-root.log"
  fi
else
  echo "==> App did not start. Log: ~/Library/Logs/tbswitcher-root.log"
  tail -5 "$HOME/Library/Logs/tbswitcher-root.log" 2>/dev/null
fi

echo
echo "Done. The app now starts as root at every login, so the admin"
echo "password dialog no longer appears (login, wake or toggling)."
echo
echo "Notes:"
echo "  * Leave 'Open at Login' UNTICKED inside the app; this LaunchAgent does it."
echo "  * 'Disable TB at Launch' can stay ticked - it now runs silently."
echo "  * Undo everything with: bash uninstall.sh"
