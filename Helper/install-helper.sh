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
KEXT_SOURCE="$2"

LABEL="com.github.tbswitcher.helper"
DEST="/Library/PrivilegedHelperTools/$LABEL"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
SOCK="/var/run/$LABEL.sock"
LOG="/var/log/$LABEL.log"
KEXT_DIR="/Library/Application Support/Turbo Boost Switcher"

if [ ! -x "$HELPER_SRC" ]; then
    echo "helper binary not executable: $HELPER_SRC" >&2
    exit 1
fi

if [ ! -d "$KEXT_SOURCE" ]; then
    echo "kext not found: $KEXT_SOURCE" >&2
    exit 1
fi

KEXT_DEST="$KEXT_DIR/$(basename "$KEXT_SOURCE")"

mkdir -p /Library/PrivilegedHelperTools
install -m 0755 -o root -g wheel "$HELPER_SRC" "$DEST"

# The daemon runs as root and accepts requests from the console user. Never
# point it at a kext inside a user-writable app/resource directory: a user
# could replace that bundle and make the daemon load it as root. Keep the
# installed copy in a root-owned, non-writable location instead.
mkdir -p "$KEXT_DIR"
rm -rf "$KEXT_DEST"
/usr/bin/ditto "$KEXT_SOURCE" "$KEXT_DEST"
chown -R root:wheel "$KEXT_DEST"
chmod -R go-w "$KEXT_DEST"
chown root:wheel "$KEXT_DIR"
chmod 0755 "$KEXT_DIR"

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
		<string>$KEXT_DEST</string>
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
