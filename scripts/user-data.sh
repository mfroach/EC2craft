#!/bin/bash
# user-data.sh — EC2 bootstrap script for Minecraft server instances.
# Waits for the data EBS volume, mounts it, installs Java + mcrcon,
# and starts Minecraft (via custom start.sh) + spot-watcher as systemd services.
#
# This is a reference copy — the deployed version is inlined in
# cloudformation/template.yaml (launch template user-data).
#
# The data volume at /opt/minecraft must contain:
#   - start.sh        (your custom launch script, e.g. Forge/Fabric/Paper)
#   - server.properties (with RCON enabled)
#   - rcon-password    (plaintext file with the RCON password)
#   - eula.txt         (eula=true)

set -euo pipefail
exec > /var/log/user-data.log 2>&1

MOUNT_POINT="/opt/minecraft"
DEVICE="/dev/sdf"
NVME_DEVICE="/dev/nvme1n1"
MC_USER="minecraft"

echo "=== Minecraft bootstrap starting ==="

# --- Wait for EBS volume to appear ---
for i in $(seq 1 60); do
  if [ -b "$NVME_DEVICE" ]; then
    DEVICE="$NVME_DEVICE"
    break
  elif [ -b "$DEVICE" ]; then
    break
  fi
  sleep 5
done

if [ ! -b "$DEVICE" ]; then
  echo "ERROR: No data volume"
  exit 1
fi

# --- Mount ---
mkdir -p "$MOUNT_POINT"
if mountpoint -q "$MOUNT_POINT"; then
  echo "$MOUNT_POINT already mounted"
else
  mount "$DEVICE" "$MOUNT_POINT"
  echo "Mounted $DEVICE to $MOUNT_POINT"
fi

# --- Install Java ---
yum install -y java-25-amazon-corretto-headless unzip || true

# --- Install mcrcon (prebuilt static binary) ---
if [ ! -f /usr/local/bin/mcrcon ]; then
  cd /tmp
  curl -sLO https://github.com/Tiiffi/mcrcon/releases/download/v0.7.2/mcrcon-0.7.2-linux-x86-64-static.zip
  unzip -o mcrcon-0.7.2-linux-x86-64-static.zip
  cp mcrcon-0.7.2-linux-x86-64-static/mcrcon /usr/local/bin/
  chmod +x /usr/local/bin/mcrcon
  rm -rf mcrcon-0.7.2-linux-x86-64-static*
fi

# --- Create minecraft user ---
id "$MC_USER" &>/dev/null || useradd -r -m -d "$MOUNT_POINT" -s /bin/bash "$MC_USER"
chown -R "$MC_USER":"$MC_USER" "$MOUNT_POINT"

# --- Minecraft systemd service (uses custom start.sh) ---
cat > /etc/systemd/system/minecraft.service <<'EOF'
[Unit]
Description=Minecraft Server
After=network.target local-fs.target
[Service]
User=minecraft
WorkingDirectory=/opt/minecraft
ExecStart=/bin/bash /opt/minecraft/start.sh
Restart=on-failure
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF

# --- Spot watcher (uses mcrcon for RCON) ---
cat > /usr/local/bin/spot-watcher.sh <<'WATCHER'
#!/bin/bash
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
WATCHER
chmod +x /usr/local/bin/spot-watcher.sh

# --- Spot watcher systemd service ---
cat > /etc/systemd/system/spot-watcher.service <<'EOF'
[Unit]
Description=EC2 Spot Interruption Watcher
After=minecraft.service
Requires=minecraft.service
[Service]
ExecStart=/usr/local/bin/spot-watcher.sh
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF

# --- Start services ---
systemctl daemon-reload
systemctl enable minecraft spot-watcher
systemctl start minecraft
sleep 10
systemctl start spot-watcher

echo "=== Minecraft bootstrap complete ==="
