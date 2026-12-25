#!/bin/bash
# Removes the service, its files and its log.
# First set Outlook back to your real IMAP server, port 993, SSL on.
set -euo pipefail
LABEL=local.outlook-imap-fix
DIR="$HOME/Library/Application Support/outlook-imap-fix"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$DIR/outlook_imap_fix.py" "$DIR/relay.log" "$DIR/relay.log.1"
rmdir "$DIR" 2>/dev/null || true
echo "Removed."
