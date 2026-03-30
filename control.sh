#!/bin/bash
# Control script for Autoclaw think cycle
# Usage: ./control.sh {status|start|stop|restart|logs|alerts|clear|reset}

set -euo pipefail

SCRIPT_DIR="/root/autoclaw"
CRON_SCHEDULE="*/5 * * * *"
CRON_COMMAND="$SCRIPT_DIR/think.sh >> $SCRIPT_DIR/think.log 2>&1"

case "${1:-}" in
    status)
        echo "Autoclaw Think Cycle Status"
        echo "============================"
        echo ""

        # Check cron
        if crontab -l 2>/dev/null | grep -q "$SCRIPT_DIR/think.sh"; then
            echo "✓ Cron job: ACTIVE"
            crontab -l | grep think.sh | sed 's/^/  → /'
        else
            echo "✗ Cron job: NOT FOUND"
        fi

        echo ""

        # Check state
        if [[ -f "$SCRIPT_DIR/state.json" ]]; then
            cycle=$(jq -r '.cycle_count' "$SCRIPT_DIR/state.json")
            restart_count=$(jq -r '.last_restart | length' "$SCRIPT_DIR/state.json")
            echo "✓ State: $cycle cycles, $restart_count tracked restarts"
        else
            echo "✗ State: NOT FOUND"
        fi

        echo ""

        # Circuit breaker status
        if [[ -d "$SCRIPT_DIR/state" ]]; then
            circuit_open=0
            circuit_halfopen=0
            circuit_issues=0

            for state_file in "$SCRIPT_DIR/state"/*.json; do
                if [[ -f "$state_file" ]]; then
                    service=$(basename "$state_file" .json)
                    circuit=$(jq -r '.circuit' "$state_file" 2>/dev/null || echo "UNKNOWN")
                    crash_count=$(jq -r '.crash_count' "$state_file" 2>/dev/null || echo 0)

                    if [[ "$circuit" == "OPEN" ]]; then
                        ((circuit_open++))
                        ((circuit_issues++))
                    elif [[ "$circuit" == "HALF_OPEN" ]]; then
                        ((circuit_halfopen++))
                        ((circuit_issues++))
                    fi
                fi
            done

            if [[ $circuit_issues -eq 0 ]]; then
                echo "✓ Circuit breakers: all CLOSED (healthy)"
            else
                echo "⚠ Circuit breakers: $circuit_open OPEN, $circuit_halfopen HALF_OPEN"
                for state_file in "$SCRIPT_DIR/state"/*.json; do
                    if [[ -f "$state_file" ]]; then
                        service=$(basename "$state_file" .json)
                        circuit=$(jq -r '.circuit' "$state_file" 2>/dev/null || echo "UNKNOWN")
                        crash_count=$(jq -r '.crash_count' "$state_file" 2>/dev/null || echo 0)

                        if [[ "$circuit" == "OPEN" ]]; then
                            echo "  🔴 $service: OPEN (crash_count=$crash_count)"
                        elif [[ "$circuit" == "HALF_OPEN" ]]; then
                            echo "  ⚠️  $service: HALF_OPEN (crash_count=$crash_count)"
                        fi
                    fi
                done
            fi
        else
            echo "✓ Circuit breakers: initialized (no state yet)"
        fi

        echo ""

        # Check logs
        if [[ -f "$SCRIPT_DIR/think.log" ]]; then
            lines=$(wc -l < "$SCRIPT_DIR/think.log")
            last=$(tail -1 "$SCRIPT_DIR/think.log" 2>/dev/null || echo "empty")
            echo "✓ Think log: $lines lines"
            echo "  Last entry: $last"
        else
            echo "✗ Think log: NOT FOUND"
        fi

        echo ""

        # Check alerts
        if [[ -f "$SCRIPT_DIR/alert.log" ]]; then
            alerts=$(wc -l < "$SCRIPT_DIR/alert.log")
            if [[ $alerts -eq 0 ]]; then
                echo "✓ Alerts: none (all clear)"
            else
                echo "⚠ Alerts: $alerts unresolved"
                tail -3 "$SCRIPT_DIR/alert.log" | sed 's/^/  → /'
            fi
        else
            echo "✓ Alerts: none (file not created yet)"
        fi

        echo ""

        # Metrics
        if [[ -f "$SCRIPT_DIR/metrics.jsonl" ]]; then
            metric_count=$(wc -l < "$SCRIPT_DIR/metrics.jsonl")
            echo "✓ Metrics: $metric_count events logged"
        else
            echo "✓ Metrics: not started yet"
        fi

        echo ""

        # Next run
        current_min=$(date +%-M)
        next_min=$(( (current_min / 5 + 1) * 5 ))
        if [[ $next_min -ge 60 ]]; then
            next_time=$(date -d "+1 hour" +"%Y-%m-%d %H:00")
        else
            next_time=$(date +"%Y-%m-%d %H:$next_min:00")
        fi
        echo "Next run: $next_time"
        ;;

    start)
        if crontab -l 2>/dev/null | grep -q "$SCRIPT_DIR/think.sh"; then
            echo "Autoclaw is already running (cron job exists)"
            exit 1
        fi

        echo "Starting Autoclaw think cycle..."
        (crontab -l 2>/dev/null; echo "$CRON_SCHEDULE $CRON_COMMAND") | crontab -
        echo "✓ Cron job registered"
        echo "  → $CRON_SCHEDULE $CRON_COMMAND"
        ;;

    stop)
        if ! crontab -l 2>/dev/null | grep -q "$SCRIPT_DIR/think.sh"; then
            echo "Autoclaw is not running (no cron job found)"
            exit 1
        fi

        echo "Stopping Autoclaw think cycle..."
        crontab -l 2>/dev/null | grep -v "$SCRIPT_DIR/think.sh" | crontab -
        echo "✓ Cron job removed"
        ;;

    restart)
        echo "Restarting Autoclaw think cycle..."
        if crontab -l 2>/dev/null | grep -q "$SCRIPT_DIR/think.sh"; then
            crontab -l 2>/dev/null | grep -v "$SCRIPT_DIR/think.sh" | crontab -
            echo "✓ Stopped"
        fi

        (crontab -l 2>/dev/null; echo "$CRON_SCHEDULE $CRON_COMMAND") | crontab -
        echo "✓ Started"
        echo "  → $CRON_SCHEDULE $CRON_COMMAND"
        ;;

    logs)
        if [[ ! -f "$SCRIPT_DIR/think.log" ]]; then
            echo "No log file found"
            exit 1
        fi

        echo "Autoclaw Think Log (last 50 lines)"
        echo "==================================="
        tail -50 "$SCRIPT_DIR/think.log"
        ;;

    alerts)
        if [[ ! -f "$SCRIPT_DIR/alert.log" ]]; then
            echo "No alerts"
            exit 0
        fi

        alert_count=$(wc -l < "$SCRIPT_DIR/alert.log")
        if [[ $alert_count -eq 0 ]]; then
            echo "No alerts (all clear)"
        else
            echo "Autoclaw Alerts ($alert_count total)"
            echo "===================="
            cat "$SCRIPT_DIR/alert.log"
        fi
        ;;

    clear)
        echo "Clearing alert log..."
        > "$SCRIPT_DIR/alert.log"
        echo "✓ Alerts cleared"
        ;;

    reset)
        echo "Resetting Autoclaw state..."
        echo '{"cycle_count":0,"last_restart":{},"last_alert_time":0}' > "$SCRIPT_DIR/state.json"
        > "$SCRIPT_DIR/think.log"
        > "$SCRIPT_DIR/alert.log"
        echo "✓ State reset to defaults"
        echo "  - Cycle count: 0"
        echo "  - Restart cooldowns: cleared"
        echo "  - Logs: cleared"
        ;;

    test)
        echo "Running manual test cycle..."
        "$SCRIPT_DIR/think.sh"
        ;;

    digest)
        echo "Running weekly digest..."
        "$SCRIPT_DIR/digest.sh"
        ;;

    metrics)
        if [[ ! -f "$SCRIPT_DIR/metrics.jsonl" ]]; then
            echo "No metrics file found"
            exit 1
        fi

        echo "Autoclaw Metrics Summary"
        echo "========================"
        echo ""

        # Total events
        total=$(wc -l < "$SCRIPT_DIR/metrics.jsonl")
        echo "Total events: $total"

        # Failures
        failures=$(jq -s 'map(select(.result == "fail")) | length' "$SCRIPT_DIR/metrics.jsonl" 2>/dev/null || echo 0)
        echo "Failures: $failures"

        # Auto-resolved
        resolved=$(jq -s 'map(select(.result == "fail" and .recovered == true)) | length' "$SCRIPT_DIR/metrics.jsonl" 2>/dev/null || echo 0)
        echo "Auto-resolved: $resolved"

        # Autonomy rate
        if [[ $failures -gt 0 ]]; then
            rate=$(awk "BEGIN {printf \"%.1f\", ($resolved / $failures) * 100}")
            echo "Autonomy rate: ${rate}%"
        else
            echo "Autonomy rate: N/A (no failures)"
        fi

        echo ""
        echo "Top 5 services by failure count:"
        jq -s 'map(select(.result == "fail")) | group_by(.service) | map({service: .[0].service, count: length}) | sort_by(.count) | reverse | .[:5] | .[] | "  \(.service): \(.count)"' "$SCRIPT_DIR/metrics.jsonl" 2>/dev/null || echo "  (unable to parse)"
        ;;

    recovery)
        if [[ ! -f "$SCRIPT_DIR/recovery-log.md" ]]; then
            echo "No recovery log found"
            exit 0
        fi

        echo "Autoclaw Recovery Log"
        echo "====================="
        cat "$SCRIPT_DIR/recovery-log.md"
        ;;

    circuits)
        echo "Circuit Breaker States"
        echo "======================"
        echo ""

        if [[ ! -d "$SCRIPT_DIR/state" ]]; then
            echo "No state directory found"
            exit 0
        fi

        circuit_open=0
        circuit_halfopen=0
        circuit_closed=0

        for state_file in "$SCRIPT_DIR/state"/*.json; do
            if [[ -f "$state_file" ]]; then
                service=$(basename "$state_file" .json)
                circuit=$(jq -r '.circuit' "$state_file" 2>/dev/null || echo "UNKNOWN")
                crash_count=$(jq -r '.crash_count' "$state_file" 2>/dev/null || echo 0)
                last_restart=$(jq -r '.last_restart' "$state_file" 2>/dev/null || echo 0)

                if [[ "$circuit" == "OPEN" ]]; then
                    echo "🔴 OPEN: $service (crash_count=$crash_count)"
                    ((circuit_open++))
                elif [[ "$circuit" == "HALF_OPEN" ]]; then
                    echo "⚠️  HALF_OPEN: $service (crash_count=$crash_count)"
                    ((circuit_halfopen++))
                else
                    if [[ $crash_count -gt 0 ]]; then
                        echo "🟡 CLOSED: $service (crash_count=$crash_count, monitoring)"
                    else
                        echo "✅ CLOSED: $service (healthy)"
                    fi
                    ((circuit_closed++))
                fi

                if [[ $last_restart -gt 0 ]]; then
                    last_restart_date=$(date -d "@$last_restart" '+%Y-%m-%d %H:%M:%S')
                    echo "   Last restart: $last_restart_date"
                fi
                echo ""
            fi
        done

        echo "Summary: $circuit_closed CLOSED, $circuit_halfopen HALF_OPEN, $circuit_open OPEN"
        ;;

    *)
        echo "Autoclaw Think Cycle Control"
        echo "============================"
        echo ""
        echo "Usage: $0 {command}"
        echo ""
        echo "Commands:"
        echo "  status    Show current status and next run time"
        echo "  start     Register cron job (if not already running)"
        echo "  stop      Remove cron job"
        echo "  restart   Stop and start cron job"
        echo "  logs      Show last 50 log entries"
        echo "  alerts    Show all unresolved alerts"
        echo "  clear     Clear alert log"
        echo "  reset     Reset state and clear logs"
        echo "  test      Run manual test cycle"
        echo "  digest    Run weekly digest report"
        echo "  metrics   Show metrics summary"
        echo "  recovery  Show recovery log"
        echo "  circuits  Show circuit breaker states"
        echo ""
        echo "Examples:"
        echo "  $0 status          # Check if running"
        echo "  $0 logs            # View recent activity"
        echo "  $0 alerts          # Check for issues"
        echo "  $0 circuits        # View circuit breaker states"
        echo "  $0 digest          # View weekly report"
        echo "  tail -f $SCRIPT_DIR/think.log  # Watch live"
        exit 1
        ;;
esac
