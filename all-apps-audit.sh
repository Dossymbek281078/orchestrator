#!/usr/bin/env bash
# all-apps audit script
# Timezone: Asia/Almaty (GMT+5)
set -euo pipefail

TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
OUT_DIR="${OUT_DIR:-./audit_out_${TS}}"
mkdir -p "$OUT_DIR"

log() { echo "[$(date +"%Y-%m-%d %H:%M:%S %Z")] $*"; }

# 0) System preflight
log "System preflight"
{
  echo "=== uname -a ==="
  uname -a
  echo
  echo "=== docker versions ==="
  docker --version || true
  docker compose version || true
  echo
  echo "=== ufw status ==="
  ufw status || true
  echo
  echo "=== listening ports 80/443 ==="
  ss -lntp | egrep ':80|:443' || true
} > "$OUT_DIR/system_preflight.txt" 2>&1

# 1) Inventory (Docker)
log "Inventory docker containers"
docker ps --format 'table {{.ID}}\t{{.Image}}\t{{.Names}}\t{{.Status}}\t{{.Ports}}' > "$OUT_DIR/docker_ps.txt"

# 2) Traefik routers discovery via labels (if using traefik)
log "Discovering Traefik routers (by container labels)"
docker inspect $(docker ps -q) | jq -r '
  .[] 
  | .Name as $name 
  | ( .Config.Labels // {} )
  | to_entries[] 
  | select(.key|test("^traefik\\.http\\.routers\\..*\\.rule$"))
  | [$name, .key, .value] 
  | @tsv' 2>/dev/null | sed 's/^\///' > "$OUT_DIR/traefik_routers.tsv" || true

# 3) Domains list — add all app domains here
DOMAINS=(
  "orchestrator.aevion-ip.com"
  # "qright.aevion-ip.com"
  # "qsign.aevion-ip.com"
)

# 4) DNS & TLS checks
log "DNS & TLS checks"
for d in "${DOMAINS[@]}"; do
  {
    echo "### $d"
    echo "A record:"
    getent ahostsv4 "$d" | awk '{print $1}' | sort -u
    echo
    echo "TLS cert (openssl s_client)"
    timeout 10 bash -lc "echo | openssl s_client -servername $d -connect ${d}:443 2>/dev/null | openssl x509 -noout -issuer -subject -enddate" || echo "TLS check failed"
    echo
  } >> "$OUT_DIR/dns_tls.txt"
done

# 5) Health endpoints — map service->URL
declare -A HEALTH_URLS=(
  ["orchestrator-api"]="https://orchestrator.aevion-ip.com/health"
  # ["qright-api"]="https://qright.aevion-ip.com/health"
  # ["qsign-service"]="https://qsign.aevion-ip.com/health"
)

log "Health checks"
for svc in "${!HEALTH_URLS[@]}"; do
  url="${HEALTH_URLS[$svc]}"
  {
    echo "### $svc -> $url"
    code=$(curl -s -o /dev/null -w "%{http_code}" "$url" || echo "000")
    echo "HTTP: $code"
    if [ "$code" = "200" ]; then
      curl -s "$url" | jq . 2>/dev/null || curl -s "$url"
    fi"
    echo
  } >> "$OUT_DIR/health.txt"
done

# 6) Postgres checks
PG_CONTAINER="$(docker ps --format '{{.Names}}' | grep -E 'postgres|pg' | head -n1 || true)"
if [ -n "$PG_CONTAINER" ]; then
  log "Checking Postgres via container: $PG_CONTAINER"
  docker exec -i "$PG_CONTAINER" psql -U postgres -c "select now() as db_time, version();" > "$OUT_DIR/postgres_basic.txt" || true
fi

# 7) Redis checks
REDIS_CONTAINER="$(docker ps --format '{{.Names}}' | grep -Ei 'redis' | head -n1 || true)"
if [ -n "$REDIS_CONTAINER" ]; then
  log "Checking Redis PING via container: $REDIS_CONTAINER"
  docker exec -i "$REDIS_CONTAINER" redis-cli PING > "$OUT_DIR/redis_ping.txt" || true
fi

# 8) Logs tail
log "Tail logs for api/worker/traefik"
for name in traefik orchestrator-api orchestrator-worker; do
  if docker ps --format '{{.Names}}' | grep -q "$name"; then
    docker logs --since 30m "$name" > "$OUT_DIR/logs_${name}.txt" 2>&1 || true
  fi
done

# 9) Resource usage snapshot
log "Resource usage snapshot"
docker stats --no-stream > "$OUT_DIR/docker_stats.txt" || true

log "Audit complete. Output dir: $OUT_DIR"
echo "$OUT_DIR" > "$OUT_DIR/.done_path"
