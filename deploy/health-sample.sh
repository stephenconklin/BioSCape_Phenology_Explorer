#!/usr/bin/env bash
#
# Health sampler — installed to ~/dashboard-watch/sample.sh by bootstrap.sh
# and run every 2 minutes by cron.
#
# Exists because the 2026-07-30 hang was invisible to every resource metric:
# the container sat at 819MB/5GB and 0.03% CPU while unreachable from outside.
# What distinguishes that failure is the established-connection count, so this
# records connections alongside the usual resource lines.
#
# Read it after an incident with:
#   grep -B25 'http=000\|health=unhealthy' ~/dashboard-watch/health.log | tail -60
#
LOG="$HOME/dashboard-watch/health.log"

# Exactly one container.  Matching on name=dashboard is not enough: under
# Jetstream2_Dashboard_Deploy it also finds dashboard-autoheal, and while a new
# version is tried beside the old one it finds both apps.  In order:
#   1. DASHBOARD_CONTAINER, if set
#   2. this repo's docker-compose.yml service
#   3. the deploy tool's container (it labels it), but not the "-previous" one
#      it sets aside during a publish
pick_container() {
  local id
  if [[ -n "${DASHBOARD_CONTAINER:-}" ]]; then
    docker ps -q --filter "name=^/?${DASHBOARD_CONTAINER}\$" | head -n 1
    return
  fi
  id=$(docker ps -q --filter label=com.docker.compose.service=dashboard | head -n 1)
  [[ -n "$id" ]] || id=$(docker ps --filter label=dashboard.framework \
    --format '{{.ID}} {{.Names}}' | awk '$2 !~ /-previous$/ {print $1; exit}')
  echo "$id"
}
C=$(pick_container 2>/dev/null)

{
  date -Is
  if [[ -n "$C" ]]; then
    echo "container=$(docker inspect "$C" --format '{{.Name}}' 2>&1)"
    docker stats --no-stream --format '{{.MemUsage}} {{.CPUPerc}}' "$C" 2>&1
    echo "health=$(docker inspect "$C" --format '{{.State.Health.Status}}' 2>&1)"
    echo "restarts=$(docker inspect "$C" --format '{{.RestartCount}}' 2>&1)"
  else
    echo "CONTAINER NOT RUNNING"
  fi

  free -m | awk '/Mem:/{print "host_mem_used="$3"MB free="$4"MB"}'
  echo "swap_used=$(free -m | awk '/Swap:/{print $3}')MB"
  df -h / | awk 'NR==2{print "root_disk="$5; if ($5+0 >= 95) print "DISK WARNING: root at "$5}'

  # The signal that separates request-slot starvation from everything else.
  echo "conns=$(ss -tn state established '( sport = :80 or sport = :443 )' 2>/dev/null | tail -n +2 | wc -l)"
  ss -tn state established '( sport = :80 or sport = :443 )' 2>/dev/null | tail -n +2 \
    | awk '{split($4,a,":"); print a[1]}' | sort | uniq -c | sort -rn | head -5

  # Ask the app itself, on the port its container publishes.  Through nginx,
  # port 80 answers with a redirect once HTTPS is on, even if the app hangs.
  APP_ADDR=$(docker port "$C" 8050/tcp 2>/dev/null | head -n 1)
  curl -sS -o /dev/null -w 'http=%{http_code} t=%{time_total}s\n' \
       --max-time 20 "http://${APP_ADDR:-127.0.0.1}/health" 2>&1
  echo "---"
} >> "$LOG" 2>&1

# Keep the log bounded — this runs 720x/day on a disk that has hit 90%.
if [[ -f "$LOG" ]] && [[ $(stat -c%s "$LOG" 2>/dev/null || echo 0) -gt 10485760 ]]; then
  tail -n 5000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi
