#!/bin/bash

# This script calculates the cost and usage of AWS resources over a specified time period.
# It accepts optional start and end date arguments. If not provided, the start date defaults
# to the first day of the current month, and the end date defaults to the previous day.
# The script provides a breakdown by service (e.g., EC2, EBS) and supports a --help option
# to display usage information.

function show_help {
    echo "Usage: $0 [-s START_DATE] [-e END_DATE]"
    echo "Calculate AWS cost and usage over a specified time period."
    echo
    echo "Options:"
    echo "  -s, --start_date START_DATE  Optional. Start date in YYYY-MM-DD format. Defaults to the first day of the current month."
    echo "  -e, --end_date END_DATE      Optional. End date in YYYY-MM-DD format. Defaults to the previous day."
    echo "  --help                       Show this help message and exit."
}

START_DATE=$(date +%Y-%m-01)
END_DATE=$(date -d "yesterday" +%Y-%m-%d)

while [[ "$#" -gt 0 ]]; do
    case $1 in
        -s|--start_date) START_DATE="$2"; shift ;;
        -e|--end_date) END_DATE="$2"; shift ;;
        --help) show_help; exit 0 ;;
        *) echo "Unknown option: $1"; show_help; exit 1 ;;
    esac
    shift
done

# Execute AWS CE command and pipe to formatter
aws ce get-cost-and-usage \
    --time-period Start=$START_DATE,End=$END_DATE \
    --granularity MONTHLY \
    --metrics "UnblendedCost" \
    --group-by Type=DIMENSION,Key=SERVICE \
    --query "ResultsByTime[0].Groups[].{S: Keys[0], C: Metrics.UnblendedCost.Amount}" \
    --output text | sed 's/\t/|/g' | \
    sort -t'|' -k1 -rn | \
    awk -F'|' 'BEGIN {
        sep = "----------------------------------------------------";
        print sep;
        printf "%-40s | %s\n", "Service", "Cost";
        print sep;
    }
    {
        printf "%-40s | $%8.2f\n", $2, $1;
        total += $1;
    }
    END {
        print sep;
        printf "%-40s | $%8.2f\n", "Total", total;
    }'
