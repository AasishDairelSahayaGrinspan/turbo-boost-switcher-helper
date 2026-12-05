#!/bin/sh
#
# Installs (or reinstalls) the Turbo Boost Switcher privileged helper.
#
# This script is executed as root by the app through
# AuthorizationExecuteWithPrivileges - the one and only password prompt the
# app will ever show. Everything after this is done over a unix socket.
#
# usage: install-helper.sh <helper-binary> <kext-path>
#
set -eu

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

HELPER_SRC="$1"
KEXT_PATH="$2"

LABEL="com.github.tbswitcher.helper"
DEST="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
SOCK="/var/run/$LABEL.sock"
LOG="/var/log/$LABEL.log"

if [ ! -x "$HELPER_SRC" ]; then
    echo "helper binary not executable: $HELPER_SRC" >&2
    exit 1
fi

if [ ! -d "$KEXT_PATH" ]; then
    echo "kext not found: $KEXT_PATH" >&2
    exit 1
fi

mkdir -p /Library/PrivilegedHelperTools
install -m 0755 -o root -g wheel "$HELPER_SRC" "$DEST"

# kextutil refuses to load a kext that is not owned by root:wheel
chown -R root:wheel "$KEXT_PATH"

# Replace any previous instance of the daemon
launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
rm -f "$SOCK"
touch "$LOG"
chown root:wheel "$LOG"
chmod 0644 "$LOG"

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$DEST</string>
		<string>$KEXT_PATH</string>
		<string>$SOCK</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ProcessType</key>
	<string>Background</string>
	<key>StandardErrorPath</key>
	<string>$LOG</string>
</dict>
</plist>
EOF

chown root:wheel "$PLIST"
chmod 0644 "$PLIST"

launchctl bootstrap system "$PLIST" 2>>"$LOG" || launchctl load -w "$PLIST" 2>>"$LOG"

echo "helper installed"
