# Minecraft Self-Healing Spot Instance — Architecture Plan

## Overview

A system that keeps a modded Minecraft server running on EC2 Spot instances with automatic recovery on interruption. Players connect via a static Elastic IP. World data lives on a persistent EBS volume that survives instance termination.

## Recovery Flow

```
Spot interruption warning (2 min notice)
        ↓
spot-watcher.sh detects it via EC2 metadata endpoint
        ↓
Sends save-all + stop to Minecraft via pure bash RCON (/dev/tcp)
        ↓
EventBridge fires on instance state change → triggers Lambda
        ↓
Lambda detaches EBS data volume + disassociates Elastic IP
        ↓
Lambda launches new instance (Spot first, On-Demand fallback)
        ↓
Lambda attaches EBS + associates EIP to new instance
        ↓
user-data mounts volume, starts Minecraft via custom start.sh
```

## Design Principles

- **Zero external dependencies** — no mcrcon, no gcc, no git. RCON is implemented in pure bash using `/dev/tcp`. Only system package installed is `java-21-amazon-corretto-headless`.
- **Custom start script** — the Minecraft service calls `/opt/minecraft/start.sh` from the data volume, supporting any modded server (Forge, Fabric, Paper, etc.).
- **Single deploy** — all code is inlined in the CloudFormation template. The `lambda/` and `scripts/` directories are readable reference copies only.

## Components

### 1. spot-watcher.sh (on-instance)

- Systemd service polling `http://169.254.169.254/latest/meta-data/spot/instance-action` every 5s
- Uses IMDSv2 (token-based metadata access)
- On detection: sends `save-all` then `stop` via pure bash RCON
- No external dependencies — uses `/dev/tcp` for RCON protocol

### 2. recovery-handler Lambda (Python)

Triggered by EventBridge on Spot interruption or instance termination.

Steps:
1. Validate instance ID matches SSM `/minecraft/instance-id`
2. Wait for old instance to terminate
3. Disassociate Elastic IP (from SSM `/minecraft/eip-allocation-id`)
4. Detach EBS data volume (from SSM `/minecraft/ebs-volume-id`)
5. Launch new instance via launch template
   - Same AZ as the EBS volume (AZ-locked)
   - Try Spot first across all configured instance types
   - Fall back to On-Demand if all Spot attempts fail
6. Wait for new instance to reach `running`
7. Attach EBS volume as `/dev/sdf`
8. Associate Elastic IP
9. Update SSM `/minecraft/instance-id`

### 3. user-data (bootstrap)

Runs on every new instance launch:
1. Wait for `/dev/sdf` (or `/dev/nvme1n1`) to appear
2. Mount to `/opt/minecraft`
3. Install `java-21-amazon-corretto-headless`
4. Create `minecraft` user
5. Start Minecraft via systemd (calls `/opt/minecraft/start.sh`)
6. Start spot-watcher via systemd

### 4. CloudFormation Stack

Resources:
- **SSM Parameters** — instance ID, volume ID, EIP allocation, instance types, subnets, launch template ID
- **Elastic IP** — static player-facing address
- **Security Group** — TCP 25565 (Minecraft), TCP 22 (SSH)
- **EBS Volume** — gp3, retained on stack deletion
- **IAM Roles** — EC2 instance role (SSM read), Lambda role (EC2 + SSM)
- **Launch Template** — AMI, security group, instance profile, inline user-data
- **Lambda Function** — inline Python (ZipFile)
- **EventBridge Rules** — Spot interruption warning + instance terminated

### 5. SSM Parameter Store (state)

| Parameter                        | Purpose                          |
|----------------------------------|----------------------------------|
| `/minecraft/instance-id`         | Current running instance         |
| `/minecraft/ebs-volume-id`       | Persistent world data volume     |
| `/minecraft/eip-allocation-id`   | Static IP for players            |
| `/minecraft/instance-types`      | Comma-separated fallback list    |
| `/minecraft/launch-template-id`  | LT for new instances             |
| `/minecraft/subnet-ids`          | Comma-separated subnet IDs       |

### 6. Data Volume Contents

The EBS volume mounted at `/opt/minecraft` must contain:

| File                | Purpose                                      |
|---------------------|----------------------------------------------|
| `start.sh`          | Custom launch script for your modded server   |
| `server.properties` | Server config (must have RCON enabled)        |
| `rcon-password`     | Plaintext file with the RCON password         |
| `eula.txt`          | Mojang EULA acceptance (`eula=true`)          |

### 7. IAM

**EC2 Instance Role:**
- Read SSM parameters under `/minecraft/*`

**Lambda Role:**
- EC2: DetachVolume, AttachVolume, DescribeVolumes, DescribeInstances, DescribeSubnets, RunInstances, CreateTags, DisassociateAddress, AssociateAddress, DescribeAddresses
- SSM: GetParameter, PutParameter
- IAM: PassRole (for EC2 instance role)
- CloudWatch Logs (via AWSLambdaBasicExecutionRole managed policy)

## Networking

- Elastic IP = static player-facing address
- EBS volume is AZ-locked — new instance always launches in same AZ
- Security group allows 25565/tcp (Minecraft) and 22/tcp (SSH)
- IMDSv2 enforced on launch template

## Recovery Timeline

| Time    | Event                                    |
|---------|------------------------------------------|
| T+0s    | Spot interruption warning                |
| T+5s    | spot-watcher detects, sends save-all     |
| T+10s   | stop issued, clean shutdown              |
| T+15s   | EventBridge fires, Lambda starts         |
| T+20s   | EBS detached, EIP disassociated          |
| T+40s   | New instance launched                    |
| T+90s   | Instance running, EBS+EIP attached       |
| T+100s  | user-data mounts volume, starts server   |
| ~T+120s | Server accepting player connections      |

## Edge Cases

- **EBS stuck in-use**: force-detach after timeout, or wait for full termination
- **Concurrent Lambda invocations**: Lambda validates instance ID against SSM — duplicate events for a different instance are skipped
- **On-Demand fallback**: runs if all Spot attempts fail; monitor via CloudWatch Logs
- **AZ failure**: would require EBS snapshot + restore to new AZ (not in v1)

## File Structure

```
├── PLAN.md                      # This file
├── README.md                    # Deployment guide
├── lambda/
│   └── recovery_handler.py      # Recovery Lambda (reference copy)
├── scripts/
│   ├── spot-watcher.sh          # Spot interruption monitor (reference copy)
│   └── user-data.sh             # Bootstrap script (reference copy)
└── cloudformation/
    └── template.yaml            # Full infrastructure stack
```
