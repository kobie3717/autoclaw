#!/bin/bash
# Autonomous Think Cycle for Claw v2.0
# Runs every 5 minutes via cron
# Monitors system health and performs auto-fixes with circuit breaker logic

set -euo pipefail

# Configuration
SCRIPT_DIR="/root/autoclaw"
LOG_FILE="$SCRIPT_DIR/think.log"
ALERT_FILE="$SCRIPT_DIR/alert.log"
STATE_FILE="$SCRIPT_DIR/state.json"
STATE_DIR="$SCRIPT_DIR/state"
METRICS_FILE="$SCRIPT_DIR/metrics.jsonl"
RECOVERY_LOG="$SCRIPT_DIR/recovery-log.md"
MAX_LOG_LINES=1000
REDIS_PASSWORD="${AUTOCLAW_REDIS_PASSWORD:-}"  # Set via env or leave empty to skip Redis checks

# Circuit breaker configuration
CIRCUIT_OPEN_THRESHOLD=3  # Open circuit after 3 consecutive failures
CIRCUIT_RECOVERY_TIME=1800  # 30 minutes before trying HALF_OPEN
DECAY_RESET_TIME=21600  # 6 hours - reset crash count to 0

# Exponential backoff delays (seconds)
BACKOFF_DELAYS=(30 60 120 300 600)  # 30s, 1m, 2m, 5m, 10m

# Expected services (from HEARTBEAT.md)
EXPECTED_DOCKER=(
    "whatsauction-api"
    "whatsapp-worker"
    "whatsbookings"
    "whatsbookings-whatsapp"
    "whatshub-api"
    "whatsmap-api"
    "whatsstatus-app"
)

# PM2 services to check (excluding claw-* which are intentionally stopped)
EXPECTED_PM2=(
    "whatsvault-api"
    "umami"
    "n8n"
)

# Utility functions
timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log() {
    echo "[$(timestamp)] $*"
}

alert() {
    echo "[$(timestamp)] $*" >> "$ALERT_FILE"
    log "$*"
}

# Initialize state directory
init_state_dir() {
    mkdir -p "$STATE_DIR"
}

# Rotate log if too large
rotate_log() {
    if [[ -f "$LOG_FILE" ]]; then
        local line_count=$(wc -l < "$LOG_FILE")
        if [[ $line_count -gt $MAX_LOG_LINES ]]; then
            tail -n $MAX_LOG_LINES "$LOG_FILE" > "$LOG_FILE.tmp"
            mv "$LOG_FILE.tmp" "$LOG_FILE"
        fi
    fi
}

# Load global state
load_state() {
    if [[ ! -f "$STATE_FILE" ]]; then
        echo '{"cycle_count":0,"last_restart":{},"last_alert_time":0}' > "$STATE_FILE"
    fi
    cat "$STATE_FILE"
}

# Save global state
save_state() {
    echo "$1" > "$STATE_FILE"
}

# Load service-specific state
load_service_state() {
    local service=$1
    local state_file="$STATE_DIR/${service}.json"

    if [[ ! -f "$state_file" ]]; then
        echo '{"crash_count":0,"last_crash":0,"last_restart":0,"circuit":"CLOSED","ai_attempt":false}' > "$state_file"
    fi
    cat "$state_file"
}

# Save service-specific state
save_service_state() {
    local service=$1
    local state=$2
    echo "$state" > "$STATE_DIR/${service}.json"
}

# Get exponential backoff delay for crash count
get_backoff_delay() {
    local crash_count=$1
    local max_idx=$((${#BACKOFF_DELAYS[@]} - 1))
    local idx=$crash_count

    if [[ $idx -gt $max_idx ]]; then
        idx=$max_idx
    fi

    echo "${BACKOFF_DELAYS[$idx]}"
}

# Check if restart is allowed based on circuit breaker and backoff
can_restart() {
    local service=$1
    local now=$(date +%s)
    local state=$(load_service_state "$service")

    local circuit=$(echo "$state" | jq -r '.circuit')
    local crash_count=$(echo "$state" | jq -r '.crash_count')
    local last_restart=$(echo "$state" | jq -r '.last_restart')
    local last_crash=$(echo "$state" | jq -r '.last_crash')

    # Apply decay: reset crash count if 6+ hours since last crash
    if [[ $crash_count -gt 0 ]] && [[ $((now - last_crash)) -gt $DECAY_RESET_TIME ]]; then
        log "🔄 Decay: resetting crash count for $service (6h+ since last issue)"
        state=$(echo "$state" | jq '.crash_count = 0 | .circuit = "CLOSED"')
        save_service_state "$service" "$state"
        crash_count=0
        circuit="CLOSED"
    fi

    # Circuit breaker: OPEN = no restarts
    if [[ "$circuit" == "OPEN" ]]; then
        # Check if recovery time has passed
        if [[ $((now - last_restart)) -gt $CIRCUIT_RECOVERY_TIME ]]; then
            log "🔄 Circuit breaker: OPEN → HALF_OPEN for $service (recovery attempt)"
            state=$(echo "$state" | jq '.circuit = "HALF_OPEN"')
            save_service_state "$service" "$state"
            return 0  # Allow one retry
        fi
        log "🚫 Circuit breaker: OPEN for $service (giving up, needs AI diagnosis)"
        return 1
    fi

    # Exponential backoff based on crash count
    local backoff=$(get_backoff_delay "$crash_count")
    if [[ $((now - last_restart)) -lt $backoff ]]; then
        log "⏳ Backoff: $service in ${backoff}s cooldown (crash_count=$crash_count)"
        return 1
    fi

    return 0
}

# Record restart and update circuit breaker
record_restart() {
    local service=$1
    local success=$2  # true/false
    local now=$(date +%s)
    local state=$(load_service_state "$service")

    state=$(echo "$state" | jq ".last_restart = $now")

    if [[ "$success" == "true" ]]; then
        # Successful restart: reset crash count and close circuit
        local old_crash_count=$(echo "$state" | jq -r '.crash_count')
        state=$(echo "$state" | jq '.crash_count = 0 | .circuit = "CLOSED"')

        if [[ $old_crash_count -gt 0 ]]; then
            log "✅ Recovery: $service crash count reset ($old_crash_count → 0)"
        fi
    else
        # Failed restart: increment crash count and update circuit
        local crash_count=$(echo "$state" | jq -r '.crash_count')
        crash_count=$((crash_count + 1))
        state=$(echo "$state" | jq ".crash_count = $crash_count | .last_crash = $now")

        if [[ $crash_count -ge $CIRCUIT_OPEN_THRESHOLD ]]; then
            state=$(echo "$state" | jq '.circuit = "OPEN"')
            log "🔴 Circuit breaker: CLOSED → OPEN for $service (crash_count=$crash_count)"
        elif [[ $crash_count -ge 2 ]]; then
            state=$(echo "$state" | jq '.circuit = "HALF_OPEN"')
            log "⚠️  Circuit breaker: CLOSED → HALF_OPEN for $service (crash_count=$crash_count)"
        fi
    fi

    save_service_state "$service" "$state"
}

# Log metric event to JSONL
log_metric() {
    local service=$1
    local check=$2
    local result=$3
    local action=${4:-}
    local recovered=${5:-}
    local now=$(date +%s)

    local metric="{\"ts\":$now,\"service\":\"$service\",\"check\":\"$check\",\"result\":\"$result\""

    if [[ -n "$action" ]]; then
        metric="$metric,\"action\":\"$action\""
    fi

    if [[ -n "$recovered" ]]; then
        metric="$metric,\"recovered\":$recovered"
    fi

    metric="$metric}"

    echo "$metric" >> "$METRICS_FILE"
}

# Append recovery learning to log
log_recovery() {
    local service=$1
    local symptom=$2
    local action=$3
    local result=$4
    local crash_count=$5

    if [[ ! -f "$RECOVERY_LOG" ]]; then
        echo "# Auto-Recovery Log" > "$RECOVERY_LOG"
        echo "" >> "$RECOVERY_LOG"
        echo "Automatically generated by Autoclaw. Records successful auto-fixes." >> "$RECOVERY_LOG"
        echo "" >> "$RECOVERY_LOG"
    fi

    cat >> "$RECOVERY_LOG" <<EOF

## $(date '+%Y-%m-%d %H:%M') — $service
- **Symptom**: $symptom
- **Action**: $action
- **Result**: $result
- **Crash count**: $crash_count
EOF
}

# Preflight check: validate dependencies before restart
preflight_check() {
    local service=$1
    local checks_passed=true

    # Check Docker Compose config (for Docker services)
    if [[ "$service" != pm2-* ]]; then
        if ! docker-compose -f /root/docker-compose.yml config -q 2>/dev/null; then
            log "❌ Preflight: Docker Compose config invalid"
            alert "🔴 NEEDS HUMAN: Docker Compose config broken, cannot restart $service"
            checks_passed=false
        fi
    fi

    # Check Redis
    if ! redis-cli -a "$REDIS_PASSWORD" ping 2>/dev/null | grep -q PONG; then
        log "❌ Preflight: Redis not responding"
        alert "🔴 NEEDS HUMAN: Redis down, cannot restart $service"
        checks_passed=false
    fi

    # Check PostgreSQL
    if ! pg_isready -q 2>/dev/null; then
        log "❌ Preflight: PostgreSQL not ready"
        alert "🔴 NEEDS HUMAN: PostgreSQL down, cannot restart $service"
        checks_passed=false
    fi

    if [[ "$checks_passed" == "true" ]]; then
        return 0
    else
        return 1
    fi
}

# AI recovery: spawn Claude Code for diagnosis when circuit is OPEN
ai_recovery() {
    local service=$1
    local state=$(load_service_state "$service")
    local ai_attempt=$(echo "$state" | jq -r '.ai_attempt')
    local circuit=$(echo "$state" | jq -r '.circuit')

    # Only trigger once per OPEN state
    if [[ "$circuit" != "OPEN" ]] || [[ "$ai_attempt" == "true" ]]; then
        return 1
    fi

    log "🤖 AI Recovery: spawning Claude Code to diagnose $service..."
    alert "🤖 AI RECOVERY: Escalating $service to Claude Code for diagnosis"

    # Mark AI attempt to avoid spam
    state=$(echo "$state" | jq '.ai_attempt = true')
    save_service_state "$service" "$state"

    local recovery_file="/tmp/recovery-${service}.md"

    # Spawn Claude Code (non-blocking, best-effort)
    local prompt="Diagnose why $service is down. Check: docker logs $service --tail 50, disk, memory, ports. Fix it if possible. Write findings to $recovery_file"

    # Try to spawn (may fail if Claude not available, that's OK)
    if command -v claude &>/dev/null; then
        timeout 300 claude -p "$prompt" --output-format json --max-turns 10 --dangerously-skip-permissions 2>/dev/null &
        log "🤖 AI Recovery: Claude Code spawned (PID $!)"
    else
        log "⚠️  AI Recovery: Claude Code not available"
        alert "🔴 NEEDS HUMAN: $service circuit OPEN, AI recovery unavailable"
    fi

    return 0
}

# Increment cycle count
increment_cycle() {
    local state=$(load_state)
    state=$(echo "$state" | jq '.cycle_count += 1')
    local cycle=$(echo "$state" | jq -r '.cycle_count')
    save_state "$state"
    echo "$cycle"
}

# Check Docker containers
check_docker() {
    log "Checking Docker containers..."
    local issues=0
    local down_containers=()

    for container in "${EXPECTED_DOCKER[@]}"; do
        local status=$(docker ps -a --filter "name=^${container}$" --format "{{.Status}}" 2>/dev/null || echo "not found")

        if [[ ! "$status" =~ ^Up ]]; then
            down_containers+=("$container")
            log "⚠️  Docker: $container is down (status: $status)"
            ((issues++))

            # Log metric: failure
            log_metric "$container" "health" "fail"

            # Check circuit breaker state
            local state=$(load_service_state "$container")
            local circuit=$(echo "$state" | jq -r '.circuit')

            if [[ "$circuit" == "OPEN" ]]; then
                log "🚫 Circuit OPEN: $container needs AI diagnosis"
                ai_recovery "$container"
                continue
            fi

            # Preflight check
            if ! preflight_check "$container"; then
                continue
            fi

            # Auto-fix: restart if allowed
            if can_restart "$container"; then
                local crash_count=$(echo "$state" | jq -r '.crash_count')
                local start_time=$(date +%s)

                log "🔧 AUTO-FIX: Restarting $container (crash_count=$crash_count)..."
                if docker restart "$container" >/dev/null 2>&1; then
                    sleep 5
                    local new_status=$(docker ps -a --filter "name=^${container}$" --format "{{.Status}}")

                    if [[ "$new_status" =~ ^Up ]]; then
                        local recovery_time=$(($(date +%s) - start_time))
                        log "✅ $container recovered in ${recovery_time}s"

                        # Record success
                        record_restart "$container" "true"
                        log_metric "$container" "health" "fail" "restart" "true"
                        log_recovery "$container" "docker down (status: $status)" "docker restart" "recovered in ${recovery_time}s" "$crash_count"
                    else
                        log "❌ $container still down after restart (status: $new_status)"

                        # Record failure
                        record_restart "$container" "false"
                        log_metric "$container" "health" "fail" "restart" "false"
                        alert "🔴 NEEDS HUMAN: $container still down after restart (status: $new_status)"
                    fi
                else
                    log "❌ Failed to execute restart for $container"
                    record_restart "$container" "false"
                    log_metric "$container" "health" "fail" "restart-failed" "false"
                    alert "🔴 NEEDS HUMAN: Failed to restart $container"
                fi
            else
                log "⏳ Backoff: $container restart blocked by circuit breaker/backoff"
            fi
        fi
    done

    if [[ $issues -eq 0 ]]; then
        log "✅ Docker: all ${#EXPECTED_DOCKER[@]} containers up"
    fi

    return $issues
}

# Check PM2 services
check_pm2() {
    log "Checking PM2 services..."
    local issues=0

    # Get all PM2 processes, exclude claw-* services
    local down_services=$(pm2 jlist 2>/dev/null | jq -r '.[] | select(.pm2_env.status != "online" and (.name | startswith("claw-") | not)) | .name')

    if [[ -n "$down_services" ]]; then
        while IFS= read -r service; do
            log "⚠️  PM2: $service is not online"
            ((issues++))

            local service_key="pm2-$service"

            # Log metric: failure
            log_metric "$service_key" "health" "fail"

            # Check circuit breaker state
            local state=$(load_service_state "$service_key")
            local circuit=$(echo "$state" | jq -r '.circuit')

            if [[ "$circuit" == "OPEN" ]]; then
                log "🚫 Circuit OPEN: $service needs AI diagnosis"
                ai_recovery "$service_key"
                continue
            fi

            # Preflight check
            if ! preflight_check "$service_key"; then
                continue
            fi

            # Auto-fix: restart if allowed
            if can_restart "$service_key"; then
                local crash_count=$(echo "$state" | jq -r '.crash_count')
                local start_time=$(date +%s)

                log "🔧 AUTO-FIX: Restarting $service (crash_count=$crash_count)..."
                if pm2 restart "$service" >/dev/null 2>&1; then
                    sleep 3
                    local status=$(pm2 jlist 2>/dev/null | jq -r ".[] | select(.name == \"$service\") | .pm2_env.status")

                    if [[ "$status" == "online" ]]; then
                        local recovery_time=$(($(date +%s) - start_time))
                        log "✅ $service recovered in ${recovery_time}s"

                        # Record success
                        record_restart "$service_key" "true"
                        log_metric "$service_key" "health" "fail" "restart" "true"
                        log_recovery "$service" "pm2 not online" "pm2 restart" "recovered in ${recovery_time}s" "$crash_count"
                    else
                        log "❌ $service still down after restart (status: $status)"

                        # Record failure
                        record_restart "$service_key" "false"
                        log_metric "$service_key" "health" "fail" "restart" "false"
                        alert "🔴 NEEDS HUMAN: $service still down after restart (status: $status)"
                    fi
                else
                    log "❌ Failed to execute restart for $service"
                    record_restart "$service_key" "false"
                    log_metric "$service_key" "health" "fail" "restart-failed" "false"
                    alert "🔴 NEEDS HUMAN: Failed to restart $service"
                fi
            else
                log "⏳ Backoff: $service restart blocked by circuit breaker/backoff"
            fi
        done <<< "$down_services"
    else
        local online_count=$(pm2 jlist 2>/dev/null | jq '[.[] | select(.pm2_env.status == "online" and (.name | startswith("claw-") | not))] | length')
        log "✅ PM2: $online_count services online"
    fi

    return $issues
}

# Check API health
check_api() {
    log "Checking API health..."
    local response=$(curl -sf http://localhost:4000/health 2>/dev/null || echo "")
    local service_key="whatsauction-api-health"

    if [[ -z "$response" ]]; then
        log "⚠️  API: health endpoint unreachable"
        log_metric "$service_key" "health" "fail"

        # Check circuit breaker state
        local state=$(load_service_state "$service_key")
        local circuit=$(echo "$state" | jq -r '.circuit')

        if [[ "$circuit" == "OPEN" ]]; then
            log "🚫 Circuit OPEN: API needs AI diagnosis"
            ai_recovery "$service_key"
            return 1
        fi

        # Preflight check
        if ! preflight_check "$service_key"; then
            return 1
        fi

        # Auto-fix: restart API container if allowed
        if can_restart "$service_key"; then
            local crash_count=$(echo "$state" | jq -r '.crash_count')
            local start_time=$(date +%s)

            log "🔧 AUTO-FIX: Restarting whatsauction-api due to health check failure (crash_count=$crash_count)..."
            if docker restart whatsauction-api >/dev/null 2>&1; then
                sleep 10
                local retry=$(curl -sf http://localhost:4000/health 2>/dev/null | jq -r '.status // empty')

                if [[ "$retry" == "ok" ]]; then
                    local recovery_time=$(($(date +%s) - start_time))
                    log "✅ API recovered in ${recovery_time}s"

                    # Record success
                    record_restart "$service_key" "true"
                    log_metric "$service_key" "health" "fail" "restart" "true"
                    log_recovery "whatsauction-api" "health endpoint unreachable" "docker restart" "recovered in ${recovery_time}s" "$crash_count"
                    return 0
                else
                    log "❌ API still down after restart"

                    # Record failure
                    record_restart "$service_key" "false"
                    log_metric "$service_key" "health" "fail" "restart" "false"
                    alert "🔴 NEEDS HUMAN: API still down after restart"
                    return 1
                fi
            else
                log "❌ Failed to execute restart for API"
                record_restart "$service_key" "false"
                log_metric "$service_key" "health" "fail" "restart-failed" "false"
                alert "🔴 NEEDS HUMAN: Failed to restart API container"
                return 1
            fi
        else
            log "⏳ Backoff: API restart blocked by circuit breaker/backoff"
            return 1
        fi
    fi

    local status=$(echo "$response" | jq -r '.status // empty')
    local uptime=$(echo "$response" | jq -r '.uptime // 0')

    if [[ "$status" == "ok" ]]; then
        log "✅ API: ok (uptime: ${uptime}s)"
        return 0
    else
        log "⚠️  API: status=$status"
        log_metric "$service_key" "health" "fail"
        return 1
    fi
}

# Check disk usage
check_disk() {
    log "Checking disk usage..."
    local usage=$(df -h / | awk 'NR==2 {print $5}' | tr -d '%')

    if [[ $usage -gt 85 ]]; then
        log "⚠️  Disk: ${usage}% used (threshold: 85%)"
        log_metric "system" "disk" "fail"
        alert "🔴 NEEDS HUMAN: Disk usage at ${usage}%"
        return 1
    else
        log "✅ Disk: ${usage}%"
        return 0
    fi
}

# Check Redis memory
check_redis() {
    log "Checking Redis memory..."
    local mem_info=$(redis-cli -a "$REDIS_PASSWORD" INFO memory 2>/dev/null || echo "")

    if [[ -z "$mem_info" ]]; then
        log "⚠️  Redis: unable to connect"
        log_metric "redis" "connection" "fail"
        return 1
    fi

    local used_memory=$(echo "$mem_info" | grep '^used_memory:' | cut -d: -f2 | tr -d '\r')
    local used_memory_mb=$((used_memory / 1024 / 1024))
    local used_memory_human=$(echo "$mem_info" | grep '^used_memory_human:' | cut -d: -f2 | tr -d '\r')

    if [[ $used_memory_mb -gt 900 ]]; then
        log "⚠️  Redis: ${used_memory_human} used (threshold: 900MB)"
        log_metric "redis" "memory" "fail"

        # Auto-fix: flush cache keys only (be conservative)
        log "🔧 AUTO-FIX: High Redis memory detected, but skipping auto-flush (too risky)"
        alert "🔴 NEEDS HUMAN: Redis memory at ${used_memory_human}, manual review needed"
        return 1
    else
        log "✅ Redis: ${used_memory_human}"
        return 0
    fi
}

# Main execution
main() {
    # Initialize state directory
    init_state_dir

    # Rotate log first
    rotate_log

    # Increment cycle count
    local cycle=$(increment_cycle)
    log "THINK CYCLE #$cycle"

    # Run all checks
    local total_issues=0

    check_docker || ((total_issues++))
    check_pm2 || ((total_issues++))
    check_api || ((total_issues++))
    check_disk || ((total_issues++))
    check_redis || ((total_issues++))

    # Summary
    if [[ $total_issues -eq 0 ]]; then
        log "ALL CLEAR"
    else
        log "ISSUES DETECTED: $total_issues check(s) failed"
    fi

    log "---"
}

# Run main function
main
