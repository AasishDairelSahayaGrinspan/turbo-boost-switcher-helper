#!/bin/sh
#
# Removes the Turbo Boost Switcher privileged helper completely.
# Run it with sudo if you ever want to get rid of it:
#
#   sudo Helper/uninstall-helper.sh
#
set -eu

PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

LABEL="com.github.tbswitcher.helper"

launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
rm -f "/Library/LaunchDaemons/$LABEL.plist"
rm -f "/Library/PrivilegedHelperTools/$LABEL"
rm -f "/var/run/$LABEL.sock"
rm -f "/var/log/$LABEL.log"

echo "helper removed"
