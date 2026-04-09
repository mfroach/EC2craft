#!/bin/bash
# spot-watcher.sh — polls EC2 metadata for Spot interruption notice
# and gracefully shuts down the Minecraft server via mcrcon.
#
# This is a reference copy — the deployed version is inlined in
# cloudformation/template.yaml (launch template user-data).

METADATA_URL="http://169.254.169.254/latest/meta-data/spot/instance-action"
TOKEN_URL="http://169.254.169.254/latest/api/token"
RCON_PASS_FILE="/opt/minecraft/rcon-password"

get_token() { curl -sf -X PUT "$TOKEN_URL" -H "X-aws-ec2-metadata-token-ttl-seconds: 300"; }
TOKEN=$(get_token)
echo "Spot watcher started"

while true; do
  CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "X-aws-ec2-metadata-token: $TOKEN" "$METADATA_URL")
  if [ "$CODE" -eq 401 ]; then
    TOKEN=$(get_token)
  elif [ "$CODE" -eq 200 ]; then
    echo "*** SPOT INTERRUPTION DETECTED ***"
    RCON_PASS=$(cat "$RCON_PASS_FILE" 2>/dev/null || echo "minecraft")
    /usr/local/bin/mcrcon -H 127.0.0.1 -P 25575 -p "$RCON_PASS" "say Server shutting down for maintenance..." "save-all" || true
    sleep 5
    /usr/local/bin/mcrcon -H 127.0.0.1 -P 25575 -p "$RCON_PASS" "stop" || true
    echo "Minecraft stopped. Waiting for termination."
    sleep 120; exit 0
  fi
  sleep 5
done
