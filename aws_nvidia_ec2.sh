#!/bin/bash
#
# DESCRIPTION:
# This script deploys, describes, or terminates an AWS GPU instance.
# It uses a clean Ubuntu 24.04 base image with pre-installed Nvidia kernel
# drivers, ideal for custom Python virtual environments (like vLLM).
#
# USAGE:
#   ./aws_nvidia_ec2.sh <start|describe|terminate> [OPTIONS]

# Function to display help message
show_help() {
    echo "Usage: $0 <start|describe|terminate> [OPTIONS]"
    echo ""
    echo "Deploy, describe, or terminate AWS Nvidia GPU instances."
    echo ""
    echo "Commands:"
    echo "  start             Deploy a new instance."
    echo "  describe          List all currently running instances in the specified region."
    echo "  terminate         Terminate a running instance. If exactly one instance is running,"
    echo "                    it will be terminated by default. If multiple are running, you MUST"
    echo "                    provide the -i flag."
    echo ""
    echo "Options for 'start':"
    echo "  -t, --type        Instance type (e.g., g6e.2xlarge, g7e.xlarge). Default: g6e.xlarge."
    echo "  -r, --region      The AWS region to deploy in. Default: us-east-1."
    echo "  -s, --startup     Path to a local bash script to pass as User Data. Default: None."
    echo "  -k, --key         SSH Key Pair name. Default: home-pc-wsl-aws-vllm."
    echo "  -v, --volume      EBS Volume size in GB. Default: 120."
    echo "  -o, --on-demand   Launch as an On-Demand instance instead of Spot. Default: False (Uses Spot)."
    echo ""
    echo "Options for 'describe':"
    echo "  -r, --region      The AWS region to query. Default: us-east-1."
    echo ""
    echo "Options for 'terminate':"
    echo "  -i, --instance    The Instance ID to terminate (e.g., i-0abcd1234efgh5678)."
    echo "                    Required ONLY if there is more than one running instance."
    echo "  -r, --region      The AWS region the instance is located in. Default: us-east-1."
    echo ""
    echo "  -h, --help        Show this help message and exit."
    echo ""
    echo "Examples:"
    echo "  $0 start                                            (Deploys g6e.xlarge in us-east-1 on Spot)"
    echo "  $0 describe -r us-west-2                            (Lists running instances in us-west-2)"
    echo "  $0 terminate                                        (Terminates the single running instance in us-east-1)"
    echo "  $0 terminate -i i-0123456789abcdef0                 (Terminates specific instance when multiple are running)"
}

# 1. Parse Command
if [ $# -eq 0 ]; then
    show_help
    exit 1
fi

ACTION=$1
if [[ "$ACTION" == "-h" || "$ACTION" == "--help" ]]; then
    show_help
    exit 0
elif [[ "$ACTION" != "start" && "$ACTION" != "describe" && "$ACTION" != "terminate" ]]; then
    echo "Error: First argument must be 'start', 'describe', or 'terminate'."
    exit 1
fi
shift # Shift past the action argument

# 2. Initialize Default Variables
INSTANCE_TYPE="g6e.xlarge"
REGION="us-east-1"
STARTUP_SCRIPT=""
KEY_NAME="home-pc-wsl-aws-vllm"
VOLUME_SIZE=120
MARKET_OPTIONS='{"MarketType":"spot"}'
TARGET_INSTANCE_ID=""

# 3. Parse Command Line Arguments
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -t|--type) INSTANCE_TYPE="$2"; shift 2;;
        -r|--region) REGION="$2"; shift 2;;
        -s|--startup) STARTUP_SCRIPT="$2"; shift 2;;
        -k|--key) KEY_NAME="$2"; shift 2;;
        -v|--volume) VOLUME_SIZE="$2"; shift 2;;
        -o|--on-demand) MARKET_OPTIONS=""; shift 1;;
        -i|--instance) TARGET_INSTANCE_ID="$2"; shift 2;;
        -h|--help) show_help; exit 0;;
        *) echo "Unknown parameter passed: $1"; exit 1;;
    esac
done

# ---------------------------------------------------------
# HELPER FUNCTION: GET RUNNING INSTANCES
# ---------------------------------------------------------
get_running_instances() {
    # Returns a TSV list: InstanceId \t PublicIpAddress \t LaunchTime
    aws ec2 describe-instances \
        --region "$REGION" \
        --filters "Name=instance-state-name,Values=running" \
        --query "Reservations[*].Instances[*].[InstanceId, PublicIpAddress, LaunchTime]" \
        --output text
}

# ---------------------------------------------------------
# DESCRIBE LOGIC
# ---------------------------------------------------------
if [[ "$ACTION" == "describe" ]]; then
    echo "--- Running Instances in $REGION ---"

    INSTANCES=$(get_running_instances)

    if [ -z "$INSTANCES" ]; then
        echo "No running instances found in $REGION."
        exit 0
    fi

    # Print Table Header
    printf "%-22s | %-16s | %-12s | %-25s\n" "Instance ID" "Public IP" "Region" "Launch Time (UTC)"
    echo "--------------------------------------------------------------------------------------"

    # Read TSV and print formatted table
    while IFS=$'\t' read -r ID IP LAUNCH_TIME; do
        # Handle cases where IP might be 'None' if it's still initializing
        IP=${IP:-"Pending..."}
        printf "%-22s | %-16s | %-12s | %-25s\n" "$ID" "$IP" "$REGION" "$LAUNCH_TIME"
    done <<< "$INSTANCES"

    echo "--------------------------------------------------------------------------------------"
    exit 0
fi

# ---------------------------------------------------------
# TERMINATE LOGIC
# ---------------------------------------------------------
if [[ "$ACTION" == "terminate" ]]; then

    # If no instance ID was provided, try to find exactly one running instance
    if [[ -z "$TARGET_INSTANCE_ID" ]]; then
        INSTANCES=$(get_running_instances)

        if [ -z "$INSTANCES" ]; then
            echo "Error: No running instances found in $REGION to terminate."
            exit 1
        fi

        # Count how many lines/instances were returned
        INSTANCE_COUNT=$(echo "$INSTANCES" | wc -l)

        if [ "$INSTANCE_COUNT" -eq 1 ]; then
            # Extract just the ID from the single line
            TARGET_INSTANCE_ID=$(echo "$INSTANCES" | awk '{print $1}')
            echo "Auto-detected single running instance: $TARGET_INSTANCE_ID"
        else
            echo "Error: Multiple running instances detected in $REGION. You must specify which one to terminate using the -i option."
            echo ""
            echo "Currently running instances:"
            printf "%-22s | %-16s | %-25s\n" "Instance ID" "Public IP" "Launch Time (UTC)"
            echo "--------------------------------------------------------------------"
            while IFS=$'\t' read -r ID IP LAUNCH_TIME; do
                printf "%-22s | %-16s | %-25s\n" "$ID" "$IP" "$LAUNCH_TIME"
            done <<< "$INSTANCES"
            exit 1
        fi
    fi

    echo "--- Terminating instance $TARGET_INSTANCE_ID in $REGION ---"
    aws ec2 terminate-instances --instance-ids "$TARGET_INSTANCE_ID" --region "$REGION" > /dev/null

    echo "------------------------------------------------"
    echo "SUCCESS: Termination signal sent for $TARGET_INSTANCE_ID."
    echo "EBS storage attached as the root volume will be automatically released."
    echo "------------------------------------------------"
    exit 0
fi

# ---------------------------------------------------------
# START LOGIC
# ---------------------------------------------------------
if [[ "$ACTION" == "start" ]]; then

    # Validate Startup Script
    USER_DATA_ARG=""
    if [ -n "$STARTUP_SCRIPT" ]; then
        if [ ! -f "$STARTUP_SCRIPT" ]; then
            echo "Error: Startup script file '$STARTUP_SCRIPT' not found!"
            exit 1
        fi
        USER_DATA_ARG="--user-data file://$STARTUP_SCRIPT"
        echo "Using startup script: $STARTUP_SCRIPT"
    fi

    # Network & Security Group Variables
    MY_IP="$(curl -s https://checkip.amazonaws.com)/32"
    SG_NAME="nvidia-access-sg-$REGION"

    if [ -z "$MARKET_OPTIONS" ]; then
        echo "!!! ON-DEMAND TIER SELECTED !!!"
    else
        echo "!!! SPOT TIER SELECTED !!!"
    fi

    echo "--- Deploying $INSTANCE_TYPE in $REGION ---"

    # Fetch Latest Deep Learning BASE AMI (Ubuntu + Nvidia Drivers ONLY)
    AMI_ID=$(aws ec2 describe-images --region $REGION \
        --owners amazon \
        --filters "Name=name,Values=Deep Learning Base OSS Nvidia Driver GPU AMI (Ubuntu 24.04)*" \
        --query 'sort_by(Images, &CreationDate)[-1].ImageId' \
        --output text)

    echo "Using AMI: $AMI_ID"

    # Handle Security Group
    VPC_ARG=""
    if [[ "$REGION" == "us-east-1" ]]; then
        VPC_ARG="--vpc-id vpc-04ae3aa1c07b66496"
    fi

    SG_ID=$(aws ec2 describe-security-groups --region $REGION \
        --filters "Name=group-name,Values=$SG_NAME" \
        --query "SecurityGroups[0].GroupId" --output text 2>/dev/null)

    if [ "$SG_ID" == "None" ] || [ -z "$SG_ID" ]; then
        echo "Creating Security Group: $SG_NAME..."
        SG_ID=$(aws ec2 create-security-group --region $REGION --group-name "$SG_NAME" --description "Nvidia Instance Access" $VPC_ARG --query 'GroupId' --output text)
        aws ec2 authorize-security-group-ingress --region $REGION --group-id "$SG_ID" --protocol tcp --port 22 --cidr "$MY_IP"
    fi

    # Execute Launch
    LAUNCH_CMD="aws ec2 run-instances --region $REGION \
        --image-id $AMI_ID \
        --instance-type $INSTANCE_TYPE \
        --key-name $KEY_NAME \
        $USER_DATA_ARG \
        --block-device-mappings '[{\"DeviceName\":\"/dev/sda1\",\"Ebs\":{\"VolumeSize\":$VOLUME_SIZE,\"VolumeType\":\"gp3\"}}]' \
        --network-interfaces '{\"AssociatePublicIpAddress\":true,\"DeviceIndex\":0,\"Groups\":[\"$SG_ID\"]}' \
        --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=nvidia-$INSTANCE_TYPE}]' \
        --query 'Instances[0].InstanceId' --output text"

    [ -n "$MARKET_OPTIONS" ] && LAUNCH_CMD="$LAUNCH_CMD --instance-market-options '$MARKET_OPTIONS'"

    INSTANCE_ID=$(eval $LAUNCH_CMD 2>&1)

    if [[ $INSTANCE_ID == i-* ]]; then
        echo "------------------------------------------------"
        echo "SUCCESS: $INSTANCE_ID ($INSTANCE_TYPE) is starting."
        echo "SSH: ssh -A -i ~/.ssh/$KEY_NAME.pem ubuntu@\$(aws ec2 describe-instances --region $REGION --instance-ids $INSTANCE_ID --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
        if [ -n "$STARTUP_SCRIPT" ]; then
            echo "Check Startup Progress: ssh in and check your script's output log (e.g. tail -f /var/log/cloud-init-output.log)"
        fi
        echo "------------------------------------------------"
    else
        echo "------------------------------------------------"
        echo "LAUNCH FAILED:"
        echo "$INSTANCE_ID"
        echo "------------------------------------------------"
    fi
fi
