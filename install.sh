#!/bin/bash
# Installs the relay as a per-user background service (LaunchAgent).
# Uses only what macOS already has. No admin rights needed.
# Usage: bash install.sh imap.example.com [local-port] [server-port]
set -euo pipefail
HOST="${1:-}"; PORT="${2:-1993}"; SPORT="${3:-993}"
if ! [[ "$HOST" =~ ^[A-Za-z0-9.-]+$ && "$PORT" =~ ^[0-9]+$ && "$SPORT" =~ ^[0-9]+$ ]]; then
  echo "Usage: bash install.sh imap.example.com [local-port] [server-port]" >&2; exit 2
fi
LABEL=local.outlook-imap-fix
DIR="$HOME/Library/Application Support/outlook-imap-fix"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
/usr/bin/perl -MIO::Socket::SSL -e 1 2>/dev/null || { echo "This version of macOS has no built-in Perl with TLS support." >&2; exit 1; }

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null && sleep 1 || true
if nc -z 127.0.0.1 "$PORT" 2>/dev/null; then
  echo "Port $PORT is already in use. Choose another one: bash install.sh $HOST 1994" >&2; exit 1
fi
mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
cat "$(cd "$(dirname "$0")" && pwd)/outlook_imap_fix.pl" > "$DIR/outlook_imap_fix.pl"
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>/usr/bin/perl</string>
    <string>$DIR/outlook_imap_fix.pl</string>
    <string>--server-port</string><string>$SPORT</string>
    <string>--port</string><string>$PORT</string>
    <string>--log</string><string>$DIR/relay.log</string>
    <string>$HOST</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
EOF
plutil -lint -s "$PLIST"
launchctl bootstrap "gui/$(id -u)" "$PLIST"
for _ in $(seq 20); do
  if nc -z 127.0.0.1 "$PORT" 2>/dev/null; then
    echo "Running. In Outlook set the incoming server to 127.0.0.1, port $PORT, SSL off."
    exit 0
  fi
  sleep 0.5
done
echo "The service did not start. See: $DIR/relay.log" >&2; exit 1
