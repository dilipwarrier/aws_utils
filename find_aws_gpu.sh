#!/bin/bash

# Function to display help message
show_help() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Search for specific AWS GPU/Accelerator instance types across regions"
    echo "and filter by your available vCPU quota."
    echo ""
    echo "Options:"
    echo "  -m, --manufacturer  GPU Manufacturer (e.g., Nvidia, AMD, Intel, Habana). Default: Nvidia."
    echo "  -g, --gpu           The specific chip name to search for (case-insensitive). Default: L40S."
    echo "  -r, --region        The AWS region or prefix to search in. Default: us-east-1."
    echo "  -q, --quota         Maximum vCPUs allowed. Default: Fetches your AWS Service Quotas dynamically."
    echo "  -h, --help          Show this help message and exit."
    echo ""
    echo "Examples:"
    echo "  $0                                   (Searches for Nvidia L40S in us-east-1)"
    echo "  $0 -m AMD                            (Searches for ALL AMD instances in us-east-1)"
    echo "  $0 -g Gaudi -r us-west-2             (Searches for Gaudi instances in us-west-2)"
    echo "  $0 -m Nvidia -g A100 -r us- -q 64    (Searches for Nvidia A100 in all US regions, max 64 vCPUs)"
}

# 1. Initialize Default Variables
MANUFACTURER="Nvidia"
GPU_QUERY="L40S"
REGION_PREFIX="us-east-1"
USER_PROVIDED_QUOTA=""

MANUF_PROVIDED=false
GPU_PROVIDED=false

# 2. Parse Command Line Arguments
while [[ "$#" -gt 0 ]]; do
    case $1 in
        -m|--manufacturer) MANUFACTURER="$2"; MANUF_PROVIDED=true; shift 2;;
        -g|--gpu) GPU_QUERY="$2"; GPU_PROVIDED=true; shift 2;;
        -r|--region) REGION_PREFIX="$2"; shift 2;;
        -q|--quota) USER_PROVIDED_QUOTA="$2"; shift 2;;
        -h|--help) show_help; exit 0;;
        *) echo "Unknown parameter passed: $1"; exit 1;;
    esac
done

# 3. Adjust defaults based on provided inputs
if [ "$MANUF_PROVIDED" = true ] && [ "$GPU_PROVIDED" = false ]; then
    GPU_QUERY=""
elif [ "$MANUF_PROVIDED" = false ] && [ "$GPU_PROVIDED" = true ]; then
    MANUFACTURER=""
fi

# 4. Fetch all available regions and filter by prefix
MATCHING_REGIONS=$(aws ec2 describe-regions --all-regions --output json | jq -r '.Regions[].RegionName' | grep "^$REGION_PREFIX")

if [ -z "$MATCHING_REGIONS" ]; then
    echo "Error: The prefix '$REGION_PREFIX' did not resolve to any active AWS regions."
    exit 1
fi

# Print search parameters
DISPLAY_MANUF=${MANUFACTURER:-"Any"}
DISPLAY_GPU=${GPU_QUERY:-"Any"}
if [ -z "$USER_PROVIDED_QUOTA" ]; then
    echo "Searching for $DISPLAY_MANUF $DISPLAY_GPU instances in: $REGION_PREFIX* (Dynamically checking quotas)"
else
    echo "Searching for $DISPLAY_MANUF $DISPLAY_GPU instances in: $REGION_PREFIX* (Max vCPUs: $USER_PROVIDED_QUOTA)"
fi

echo "------------------------------------------------------------------------------------------------------------------------------------------------------------"
printf "%-15s | %-18s | %-16s | %-25s | %-6s | %-10s | %-20s | %-6s | %-6s\n" "Region" "Instance Type" "GPU Manufacturer" "Accelerator Name" "Count" "VRAM (GB)" "CPU" "vCPUs" "Quota"
echo "------------------------------------------------------------------------------------------------------------------------------------------------------------"

# 5. Loop through regions
for REGION in $MATCHING_REGIONS; do
    if [ -z "$USER_PROVIDED_QUOTA" ]; then
        QUOTAS_JSON=$(aws ec2 describe-instance-types 2>/dev/null; aws service-quotas list-service-quotas --service-code ec2 --region "$REGION" --output json 2>/dev/null)
    fi

    aws ec2 describe-instance-types \
        --region "$REGION" \
        --output json 2>/dev/null | jq -r --arg QUERY "$GPU_QUERY" --arg MANUF "$MANUFACTURER" '
        .InstanceTypes[]?
        | select(.GpuInfo != null)
        | select($MANUF == "" or ((.GpuInfo.Gpus[0].Manufacturer // "") | ascii_downcase | contains($MANUF | ascii_downcase)))
        | select($QUERY == "" or ((.GpuInfo.Gpus[0].Name // "") | ascii_downcase | contains($QUERY | ascii_downcase)))
        | [
            .InstanceType,
            (.GpuInfo.Gpus[0].Manufacturer // "N/A"),
            (.GpuInfo.Gpus[0].Name // "N/A"),
            .GpuInfo.Gpus[0].Count,
            .GpuInfo.Gpus[0].MemoryInfo.SizeInMiB,
            "\(.ProcessorInfo.Manufacturer) \(.ProcessorInfo.SustainedClockSpeedInGhz)GHz",
            .VCpuInfo.DefaultVCpus
          ]
        | @tsv' | while IFS=$'\t' read -r TYPE GPU_MANUF NAME COUNT MEM CPU VCPUS; do

            if [ -n "$USER_PROVIDED_QUOTA" ]; then
                LIMIT="$USER_PROVIDED_QUOTA"
            else
                FAMILY_LOWER=$(echo "$TYPE" | grep -o '^[a-z]*')
                if [[ "$FAMILY_LOWER" == "g" ]]; then
                    SEARCH_TERM="g and vt"
                elif [[ "$FAMILY_LOWER" == "inf" || "$FAMILY_LOWER" == "trn" ]]; then
                    SEARCH_TERM="${FAMILY_LOWER}"
                else
                    SEARCH_TERM="${FAMILY_LOWER} "
                fi

                LIMIT=$(echo "$QUOTAS_JSON" | jq -r --arg st "$SEARCH_TERM" '.Quotas[]? | select((.QuotaName | ascii_downcase | contains("on-demand")) and (.QuotaName | ascii_downcase | contains($st))) | .Value' | head -n 1)

                if [[ "$LIMIT" == "null" || -z "$LIMIT" ]]; then
                    DEFAULT_QUOTAS_JSON=$(aws service-quotas list-aws-default-service-quotas --service-code ec2 --region "$REGION" --output json 2>/dev/null)
                    LIMIT=$(echo "$DEFAULT_QUOTAS_JSON" | jq -r --arg st "$SEARCH_TERM" '.Quotas[]? | select((.QuotaName | ascii_downcase | contains("on-demand")) and (.QuotaName | ascii_downcase | contains($st))) | .Value' | head -n 1)
                fi

                LIMIT=${LIMIT:-0}
                if [[ "$LIMIT" == "null" ]]; then LIMIT=0; fi
            fi

            if (( $(echo "$VCPUS <= $LIMIT" | bc -l) )); then
                VRAM_GB=$(echo "scale=2; $MEM / 1024" | bc)
                printf "%-15s | %-18s | %-16s | %-25s | %-6s | %-10.2f | %-20s | %-6s | %-6s\n" "$REGION" "$TYPE" "$GPU_MANUF" "$NAME" "$COUNT" "$VRAM_GB" "$CPU" "$VCPUS" "$LIMIT"
            fi
        done
done
