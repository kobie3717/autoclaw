#!/bin/bash
# Weekly Digest for Autoclaw
# Summarizes autonomy metrics and service health
# Run via cron: 0 9 * * 1 /root/autoclaw/digest.sh >> /root/autoclaw/digest.log

set -euo pipefail

SCRIPT_DIR="/root/autoclaw"
METRICS_FILE="$SCRIPT_DIR/metrics.jsonl"
STATE_DIR="$SCRIPT_DIR/state"
RECOVERY_LOG="$SCRIPT_DIR/recovery-log.md"

timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

echo "========================================"
echo "Autoclaw Weekly Digest"
echo "Generated: $(timestamp)"
echo "========================================"
echo ""

# Check if metrics file exists
if [[ ! -f "$METRICS_FILE" ]]; then
    echo "No metrics available (metrics file not found)"
    exit 0
fi

# Get time range (last 7 days)
now=$(date +%s)
week_ago=$((now - 604800))  # 7 days = 604800 seconds

# Count total incidents
total_incidents=$(jq -s --arg start "$week_ago" 'map(select(.ts >= ($start | tonumber) and .result == "fail")) | length' "$METRICS_FILE" 2>/dev/null || echo 0)

# Count auto-resolved (recovered = true)
auto_resolved=$(jq -s --arg start "$week_ago" 'map(select(.ts >= ($start | tonumber) and .result == "fail" and .recovered == true)) | length' "$METRICS_FILE" 2>/dev/null || echo 0)

# Count escalated (recovered = false or no action)
escalated=$(jq -s --arg start "$week_ago" 'map(select(.ts >= ($start | tonumber) and .result == "fail" and (.recovered == false or .recovered == null))) | length' "$METRICS_FILE" 2>/dev/null || echo 0)

# Calculate autonomy rate
autonomy_rate=0
if [[ $total_incidents -gt 0 ]]; then
    autonomy_rate=$(awk "BEGIN {printf \"%.1f\", ($auto_resolved / $total_incidents) * 100}")
fi

echo "## Summary"
echo ""
echo "Total Incidents: $total_incidents"
echo "Auto-Resolved: $auto_resolved"
echo "Escalated to Human: $escalated"
echo "Autonomy Rate: ${autonomy_rate}%"
echo ""

# Most problematic service
if [[ $total_incidents -gt 0 ]]; then
    echo "## Most Problematic Services"
    echo ""
    jq -s --arg start "$week_ago" '
        map(select(.ts >= ($start | tonumber) and .result == "fail"))
        | group_by(.service)
        | map({service: .[0].service, count: length})
        | sort_by(.count)
        | reverse
        | .[:5]
        | .[]
        | "  \(.service): \(.count) incidents"
    ' "$METRICS_FILE" 2>/dev/null || echo "  (unable to parse)"
    echo ""
fi

# Circuit breaker status
echo "## Circuit Breaker Status"
echo ""
circuit_open_count=0
circuit_halfopen_count=0

if [[ -d "$STATE_DIR" ]]; then
    for state_file in "$STATE_DIR"/*.json; do
        if [[ -f "$state_file" ]]; then
            service=$(basename "$state_file" .json)
            circuit=$(jq -r '.circuit' "$state_file" 2>/dev/null || echo "UNKNOWN")
            crash_count=$(jq -r '.crash_count' "$state_file" 2>/dev/null || echo 0)

            if [[ "$circuit" == "OPEN" ]]; then
                echo "  🔴 OPEN: $service (crash_count=$crash_count)"
                ((circuit_open_count++))
            elif [[ "$circuit" == "HALF_OPEN" ]]; then
                echo "  ⚠️  HALF_OPEN: $service (crash_count=$crash_count)"
                ((circuit_halfopen_count++))
            elif [[ $crash_count -gt 0 ]]; then
                echo "  🟡 CLOSED: $service (crash_count=$crash_count, monitoring)"
            fi
        fi
    done

    if [[ $circuit_open_count -eq 0 ]] && [[ $circuit_halfopen_count -eq 0 ]]; then
        echo "  ✅ All circuits CLOSED (healthy)"
    fi
else
    echo "  No state directory found"
fi

echo ""

# Recent recoveries
echo "## Recent Auto-Recoveries"
echo ""
if [[ -f "$RECOVERY_LOG" ]]; then
    recovery_count=$(grep -c "^## " "$RECOVERY_LOG" 2>/dev/null || echo 0)
    echo "Total logged recoveries: $recovery_count"
    echo ""

    # Show last 5 recoveries
    echo "Last 5 recoveries:"
    echo ""
    tail -n 50 "$RECOVERY_LOG" | grep -A 4 "^## " | tail -n 30 || echo "  (none in recent history)"
else
    echo "No recovery log found (no auto-fixes yet)"
fi

echo ""

# Recommendations
echo "## Recommendations"
echo ""

if [[ $circuit_open_count -gt 0 ]]; then
    echo "⚠️  $circuit_open_count service(s) have OPEN circuits - needs human diagnosis"
fi

if [[ $escalated -gt 5 ]]; then
    echo "⚠️  High escalation rate ($escalated incidents) - check alert.log"
fi

if [[ $total_incidents -eq 0 ]]; then
    echo "✅ Perfect week! No incidents detected."
elif [[ $autonomy_rate == "100.0" ]]; then
    echo "✅ 100% autonomy! All incidents auto-resolved."
elif (( $(echo "$autonomy_rate > 80.0" | bc -l) )); then
    echo "✅ Strong autonomy rate (${autonomy_rate}%)"
else
    echo "⚠️  Low autonomy rate (${autonomy_rate}%) - consider tuning thresholds"
fi

echo ""
echo "========================================"
echo "End of Digest"
echo "========================================"
