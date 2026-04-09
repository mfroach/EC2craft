"""
Minecraft Spot Instance Recovery Handler

Triggered by EventBridge on EC2 Spot interruption or instance state-change
to terminated. Detaches EBS + EIP from the dying instance, launches a
replacement (Spot first, On-Demand fallback), and re-attaches everything.

This is a reference copy — the deployed version is inlined in
cloudformation/template.yaml (Lambda ZipFile).
"""

import json
import time
import boto3

ec2 = boto3.client("ec2")
ssm = boto3.client("ssm")
PREFIX = "/minecraft"


def get_param(name):
    return ssm.get_parameter(Name=f"{PREFIX}/{name}")["Parameter"]["Value"]


def put_param(name, value):
    ssm.put_parameter(Name=f"{PREFIX}/{name}", Value=value, Overwrite=True)


def wait_volume(vid, target="available", timeout=120):
    for _ in range(timeout // 5):
        if ec2.describe_volumes(VolumeIds=[vid])["Volumes"][0]["State"] == target:
            return
        time.sleep(5)
    raise TimeoutError(f"Volume {vid} not {target}")


def wait_instance(iid, target="running", timeout=180):
    for _ in range(timeout // 5):
        state = ec2.describe_instances(InstanceIds=[iid])["Reservations"][0]["Instances"][0]["State"]["Name"]
        if state == target:
            return
        time.sleep(5)
    raise TimeoutError(f"Instance {iid} not {target}")


def handler(event, context):
    print(json.dumps(event))
    instance_id = event.get("detail", {}).get("instance-id", "")
    current_id = get_param("instance-id")
    if instance_id != current_id:
        print(f"Ignoring {instance_id}, current={current_id}")
        return {"status": "skipped"}

    vol_id = get_param("ebs-volume-id")
    eip_id = get_param("eip-allocation-id")

    # Terminate if stopped, then wait for termination
    try:
        state = ec2.describe_instances(InstanceIds=[instance_id])["Reservations"][0]["Instances"][0]["State"]["Name"]
        if state == "stopped":
            ec2.terminate_instances(InstanceIds=[instance_id])
            print(f"Terminated stopped instance {instance_id}")
        if state != "terminated":
            wait_instance(instance_id, "terminated", 120)
    except Exception:
        pass

    # Disassociate EIP
    try:
        addrs = ec2.describe_addresses(AllocationIds=[eip_id])["Addresses"]
        if addrs and addrs[0].get("AssociationId"):
            ec2.disassociate_address(AssociationId=addrs[0]["AssociationId"])
    except Exception as e:
        print(f"EIP: {e}")

    # Detach volume
    vol = ec2.describe_volumes(VolumeIds=[vol_id])["Volumes"][0]
    if vol["State"] == "in-use":
        ec2.detach_volume(VolumeId=vol_id, Force=True)
        wait_volume(vol_id, "available")

    # Launch replacement
    lt_id = get_param("launch-template-id")
    types = get_param("instance-types").split(",")
    az = ec2.describe_volumes(VolumeIds=[vol_id])["Volumes"][0]["AvailabilityZone"]
    subnets = ec2.describe_subnets(SubnetIds=get_param("subnet-ids").split(","))["Subnets"]
    subnet = next((s["SubnetId"] for s in subnets if s["AvailabilityZone"] == az), None)

    new_id = None
    for market in ["spot", "on-demand"]:
        for itype in types:
            try:
                params = dict(
                    LaunchTemplate={"LaunchTemplateId": lt_id, "Version": "$Latest"},
                    InstanceType=itype.strip(), MinCount=1, MaxCount=1, SubnetId=subnet,
                    TagSpecifications=[{"ResourceType": "instance", "Tags": [
                        {"Key": "minecraft-server", "Value": "true"},
                        {"Key": "Name", "Value": "minecraft-server"}]}])
                if market == "spot":
                    params["InstanceMarketOptions"] = {"MarketType": "spot", "SpotOptions": {"SpotInstanceType": "one-time"}}
                new_id = ec2.run_instances(**params)["Instances"][0]["InstanceId"]
                print(f"Launched {new_id} ({market}/{itype})")
                break
            except Exception as e:
                print(f"Failed {market}/{itype}: {e}")
        if new_id:
            break

    if not new_id:
        raise RuntimeError("All launch attempts failed")

    wait_instance(new_id, "running")
    ec2.attach_volume(VolumeId=vol_id, InstanceId=new_id, Device="/dev/sdf")
    wait_volume(vol_id, "in-use")
    ec2.associate_address(AllocationId=eip_id, InstanceId=new_id)
    put_param("instance-id", new_id)
    return {"status": "recovered", "instance_id": new_id}
