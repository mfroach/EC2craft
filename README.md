# Minecraft Self-Healing Spot Instance Server

Runs a Minecraft server on EC2 Spot instances with automatic recovery. When AWS reclaims the Spot instance, the system gracefully shuts down the server, launches a replacement instance, and reattaches the world data — all within ~2 minutes.

*Note!* I generated this with Claude. I looked over much of it but I am not an expert in CloudFormation, and cannot affirm you won't see unexpected costs or issues. This does explicitly bring in two packages:
- java-25-amazon-corretto-headless (and its dependencies via dnf)
- mcrcon (binary downloaded from https://github.com/tiiffi/mcrcon releases)

## How It Works

1. **spot-watcher** on the instance polls EC2 metadata for the 2-minute interruption warning
2. On detection, it sends `save-all` and `stop` to Minecraft via [mcrcon](https://github.com/Tiiffi/mcrcon)
3. **EventBridge** detects the instance state change and triggers the **recovery Lambda**
4. Lambda detaches the EBS data volume and Elastic IP from the dying instance
5. Lambda launches a new instance (tries Spot first, falls back to On-Demand)
6. Lambda attaches the EBS volume + Elastic IP to the new instance
7. **user-data** on the new instance mounts the volume and starts Minecraft via your custom `start.sh`

Players always connect to the same IP address. World data persists across interruptions.

## Prerequisites

- AWS CLI configured with appropriate credentials
- A VPC with at least one subnet
- An EC2 key pair (optional, for SSH access)
- Your modded Minecraft server files (Forge, Fabric, Paper, etc.)

## Deploy

### 1. Deploy the CloudFormation stack

*Note!* Your EBS volume has to be in the same AZ as the subnets attached to the spot instances or it cannot be attached.

```bash
aws cloudformation deploy \
  --template-file cloudformation/template.yaml \
  --stack-name minecraft-server \
  --parameter-overrides \
    VpcId=vpc-xxxxxxxx \
    SubnetIds=subnet-aaaaaaaa,subnet-bbbbbbbb \
    KeyName=my-key-pair \
    EbsVolumeSize=20 \
    InstanceTypes="t3.medium,t3a.medium,c6a.large,m6a.large,m6i.large,c5a.large" \
  --capabilities CAPABILITY_NAMED_IAM
```

### 2. Get the stack outputs

```bash
aws cloudformation describe-stacks --stack-name minecraft-server \
  --query 'Stacks[0].Outputs' --output table
```

Note the **ElasticIP** (give this to players) and **DataVolumeId**.

### 3. Prepare the data volume

Launch the first instance to set up the world data:

```bash
VOLUME_ID=$(aws cloudformation describe-stacks --stack-name minecraft-server \
  --query 'Stacks[0].Outputs[?OutputKey==`DataVolumeId`].OutputValue' --output text)

LT_ID=$(aws cloudformation describe-stacks --stack-name minecraft-server \
  --query 'Stacks[0].Outputs[?OutputKey==`LaunchTemplateId`].OutputValue' --output text)

# Launch first instance (On-Demand for setup)
INSTANCE_ID=$(aws ec2 run-instances \
  --launch-template LaunchTemplateId=$LT_ID,Version=\$Latest \
  --instance-type t3.medium \
  --subnet-id subnet-aaaaaaaa \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=minecraft-server,Value=true},{Key=Name,Value=minecraft-server}]' \
  --query 'Instances[0].InstanceId' --output text)

aws ec2 wait instance-running --instance-ids $INSTANCE_ID

# Attach the data volume
aws ec2 attach-volume --volume-id $VOLUME_ID --instance-id $INSTANCE_ID --device /dev/sdf

# Associate the Elastic IP
EIP_ALLOC=$(aws cloudformation describe-stacks --stack-name minecraft-server \
  --query 'Stacks[0].Outputs[?OutputKey==`EipAllocationId`].OutputValue' --output text)
aws ec2 associate-address --allocation-id $EIP_ALLOC --instance-id $INSTANCE_ID

# Update SSM with the instance ID
aws ssm put-parameter --name /minecraft/instance-id --value $INSTANCE_ID --overwrite
```

### 4. First-time volume setup

SSH into the instance and format/populate the data volume:

```bash
ssh -i my-key-pair.pem ec2-user@<elastic-ip>

# Format the volume (FIRST TIME ONLY — this erases data)
sudo mkfs -t ext4 /dev/nvme1n1
sudo mkdir -p /opt/minecraft
sudo mount /dev/nvme1n1 /opt/minecraft
```

Upload your modded server files and create the required files:

```bash
# Create your custom start script
cat > /opt/minecraft/start.sh <<'EOF'
#!/bin/bash
# Example for Forge — adjust for your modloader
exec java -Xmx3G -Xms2G -jar forge-server.jar nogui
EOF
chmod +x /opt/minecraft/start.sh

# Enable RCON in server.properties:
#   enable-rcon=true
#   rcon.port=25575
#   rcon.password=<your-password>

# Save the RCON password for the spot-watcher
echo "<your-password>" | sudo tee /opt/minecraft/rcon-password

# Accept the EULA
echo "eula=true" | sudo tee /opt/minecraft/eula.txt

# Set ownership
sudo chown -R minecraft:minecraft /opt/minecraft

# Restart the minecraft service
sudo systemctl restart minecraft
```

### 5. Verify

```bash
# Check Minecraft is running
sudo systemctl status minecraft

# Check spot-watcher is running
sudo systemctl status spot-watcher

# Check server logs
sudo journalctl -u minecraft -f

# Test from a Minecraft client — connect to the Elastic IP
```

## Data Volume Layout

The EBS volume at `/opt/minecraft` must contain:

| File | Purpose |
|---|---|
| `start.sh` | Your custom launch script (Forge, Fabric, Paper, etc.) |
| `server.properties` | Server config with RCON enabled |
| `rcon-password` | Plaintext file with the RCON password |
| `eula.txt` | Mojang EULA acceptance (`eula=true`) |

## File Structure

```
├── PLAN.md                      # Architecture and design doc
├── README.md                    # This file
├── lambda/
│   └── recovery_handler.py      # Recovery Lambda (reference copy)
├── scripts/
│   ├── spot-watcher.sh          # Spot interruption monitor (reference copy)
│   └── user-data.sh             # Bootstrap script (reference copy)
└── cloudformation/
    └── template.yaml            # Full infrastructure stack
```

The `lambda/` and `scripts/` directories contain standalone reference copies. The actual deployed code is inlined in the CloudFormation template (launch template user-data and Lambda ZipFile).

## Configuration

| SSM Parameter | Description |
|---|---|
| `/minecraft/instance-id` | Current running instance ID |
| `/minecraft/ebs-volume-id` | Data volume ID |
| `/minecraft/eip-allocation-id` | Elastic IP allocation ID |
| `/minecraft/instance-types` | Comma-separated instance type preference list |
| `/minecraft/launch-template-id` | Launch template ID |
| `/minecraft/subnet-ids` | Comma-separated subnet IDs |

## Costs

- **Spot instances**: typically 60-90% cheaper than On-Demand
- **EBS gp3 volume**: ~$0.08/GB/month
- **Elastic IP**: free while associated with a running instance; $0.005/hr when idle
- **Lambda**: negligible (runs only on recovery events)

Use the [AWS Pricing Calculator](https://calculator.aws/) for detailed estimates.

## Teardown

```bash
# Delete the stack (EBS volume is retained due to DeletionPolicy)
aws cloudformation delete-stack --stack-name minecraft-server

# Manually delete the EBS volume if no longer needed
aws ec2 delete-volume --volume-id vol-xxxxxxxx
```
