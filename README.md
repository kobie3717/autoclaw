# AutoClaw

Self-healing infrastructure watchdog. Pure bash, zero dependencies.

Monitors your services every 5 minutes. When something breaks, it fixes it — escalating through 4 tiers until it works or calls for help.

## How It Works

```
Service Down
    ↓
Tier 1: Preflight check (is the config valid?)
    ↓
Tier 2: Auto-restart with exponential backoff
    ↓
Tier 3: Circuit breaker opens → Claude Code diagnoses
    ↓
Tier 4: Alerts human
```

Most outages are "just restart it." AutoClaw handles those at 3AM so you don't have to.

## Features

- **Circuit breakers** — CLOSED → HALF_OPEN → OPEN state machine per service. Prevents restart loops.
- **Exponential backoff** — 30s → 1min → 2min → 5min → 10min. Crash counter decays after 6h stability.
- **Preflight checks** — Validates Docker/Redis/Postgres before restarting. Won't restart a config issue.
- **AI recovery** — When bash can't fix it, spawns Claude Code CLI to diagnose from logs.
- **Incident metrics** — JSONL log of every failure and action taken.
- **Recovery learnings** — Markdown log of what broke and how it was fixed.
- **Weekly digest** — Autonomy rate, most problematic services, trend analysis.
- **Log rotation** — Keeps last 1000 lines. Never fills your disk.

## Quick Start

```bash
git clone https://github.com/kobie3717/autoclaw.git
cd autoclaw

# Edit think.sh to match your services:
# - DOCKER_CONTAINERS: which containers to monitor
# - PM2_SERVICES: which PM2 processes to watch
# - API_HEALTH_URL: your API health endpoint
# - REDIS_PASSWORD: your Redis password (or remove Redis check)

chmod +x think.sh control.sh digest.sh

# Install cron (runs every 5 minutes)
(crontab -l 2>/dev/null; echo "*/5 * * * * $(pwd)/think.sh >> $(pwd)/think.log 2>&1") | crontab -
(crontab -l 2>/dev/null; echo "0 9 * * 1 $(pwd)/digest.sh >> $(pwd)/digest.log 2>&1") | crontab -

# Run first cycle
./think.sh
```

## Commands

```bash
./control.sh status     # Overview + circuit states
./control.sh logs       # Recent activity
./control.sh alerts     # Things needing human attention
./control.sh circuits   # Circuit breaker states
./control.sh metrics    # Incident statistics
./control.sh recovery   # What it's fixed and how
./control.sh digest     # Generate weekly report
./control.sh reset      # Reset all state
```

## What It Monitors

Configurable in `think.sh`. Default checks:

| Check | Action on Failure |
|-------|-------------------|
| Docker containers | `docker restart <name>` |
| PM2 processes | `pm2 restart <name>` |
| API health endpoint | Restart API container |
| Disk usage (>85%) | Alert only |
| Redis memory (>900MB) | Alert only |

## Circuit Breaker

```
         ┌─────────┐
         │ CLOSED  │  Normal — restarts allowed
         └────┬────┘
              │ 2 failed restarts
         ┌────▼────┐
         │HALF_OPEN│  Warning — monitoring closely
         └────┬────┘
              │ 3 failed restarts
         ┌────▼────┐
         │  OPEN   │  Critical — AI diagnosis triggered
         └────┬────┘
              │ 30 min cooldown
         ┌────▼────┐
         │HALF_OPEN│  One more chance
         └─────────┘
```

## Exponential Backoff

| Crash # | Wait Before Retry |
|---------|-------------------|
| 1 | 30 seconds |
| 2 | 1 minute |
| 3 | 2 minutes |
| 4 | 5 minutes |
| 5+ | 10 minutes |

Counter resets to 0 after 6 hours of stability.

## AI Recovery (Level 3)

When the circuit breaker opens, AutoClaw can spawn [Claude Code](https://claude.ai/code) to diagnose:

```bash
claude -p "Diagnose why $SERVICE is down. Check logs, ports, disk, memory. Fix if possible." \
  --output-format json --max-turns 10
```

Requires `claude` CLI in PATH. Optional — works without it (just escalates to human alert).

## File Structure

```
autoclaw/
├── think.sh          # Main cycle (cron every 5min)
├── control.sh        # CLI interface
├── digest.sh         # Weekly report generator
├── state/            # Per-service circuit breaker state (gitignored)
├── think.log         # Activity log (gitignored)
├── alert.log         # Human-required alerts (gitignored)
├── metrics.jsonl     # Incident data (gitignored)
└── recovery-log.md   # What broke + how it was fixed (gitignored)
```

## Configuration

Edit the top of `think.sh`:

```bash
CIRCUIT_OPEN_THRESHOLD=3          # Open circuit after N crashes
CIRCUIT_RECOVERY_TIME=1800        # 30min before retry
DECAY_RESET_TIME=21600            # 6h stability resets crash counter
BACKOFF_DELAYS=(30 60 120 300 600)  # Seconds between retries
DISK_THRESHOLD=85                 # Alert at X% disk usage
REDIS_MAX_MB=900                  # Alert at X MB Redis memory
```

## Requirements

- Bash 4+
- `jq` (for JSON parsing)
- `curl` (for health checks)
- Docker and/or PM2 (depending on your stack)
- `claude` CLI (optional, for AI recovery)

## Performance

- CPU: <1% (runs every 5 min, takes ~1 second)
- Memory: ~10MB
- Disk: <100KB logs (auto-rotated)

## Credits

Patterns scavenged from:
- [Ralph](https://github.com/frankbria/ralph-claude-code) — circuit breaker state machine
- [openclaw-self-healing](https://github.com/Ramsbaby/openclaw-self-healing) — exponential backoff, recovery learnings
- [Mission Control](https://github.com/MeisnerDan/mission-control) — AI escalation, preflight checks

## License

MIT
