#!/bin/bash
# Verifies the gates' healthcheck (config/gate/health.sh): the master's
# `gate` (entrypoint.sh, gate.yml) in front of two stand-ins answering as
# Loki and Mimir (traefik/whoami on loki:3100 and mimir:9009), and the
# OTLP gate (otlp-entrypoint.sh, otlp.yml) beside Alloy v1.21.3 with the
# module's receiver on 127.0.0.1:4318, both as compose.yml runs them
# (Traefik v3.7.13 by digest, uid 10001, init, restart unless-stopped, the
# compose healthcheck's command; faster interval and QD_GATE_HUNG_LIMIT=3
# here). It shows, for each gate:
#   - healthy once started, and no line in its output per check;
#   - its upstreams frozen (docker pause: connections taken, no answer):
#     Traefik's 504 within 2 s, unhealthy, not restarted; thawed: healthy;
#   - Traefik stopped (SIGSTOP: a gate that hangs instead of exiting):
#     unhealthy, then killed by the check (one error line in its output)
#     and started again by Docker, healthy again;
#   - the watcher gone: the same.
# Containers, network and the temporary folder are named qs-verify-health-…
# and removed on exit, also on failure.
#
#   bash tools/verify/gate_health.sh
set -u
export LC_ALL=C
P=qs-verify-health
NET=$P-net
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GATE_IMAGE=traefik:v3.7.13@sha256:24841fe2de7304c149343d877d2923b4c8800a38ba015dea9174c23b20e344a0
ALLOY_IMAGE=grafana/alloy:v1.21.3@sha256:8ab871206bd2d8f89277f53abffee5f452a293980788d52f85fa183a87a505a4
STANDIN_IMAGE=traefik/whoami:v1.11
CORE=qd-master
FAILED=0
D=$(mktemp -d)
chmod 755 "$D"

cleanup() {
  docker ps -aq --filter "name=^/$P-" | xargs -r docker rm -f >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT TERM

ok() { printf '[OK  ] %s\n' "$*"; }
ko() { printf '[FAIL] %s\n' "$*"; FAILED=1; }
expect() { if [ "$2" = "$3" ]; then ok "$1: $3"; else ko "$1: expected '$2', got '$3'"; fi; }

# --- A throwaway CA and the machine copy ---------------------------------------
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
  -subj "/O=qd/CN=qs verify health" -addext "basicConstraints=critical,CA:TRUE" \
  -keyout "$D/ca.key" -out "$D/ca.crt" 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/O=qd/OU=app/CN=$CORE" \
  -keyout "$D/m.key" -out "$D/m.csr" 2>/dev/null
printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:%s\n' "$CORE" >"$D/ext"
openssl x509 -req -in "$D/m.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" -CAcreateserial \
  -extfile "$D/ext" -days 1 -out "$D/m.crt" 2>/dev/null
mkdir -p "$D/machine" "$D/gate" "$D/alloy"
cat "$D/m.crt" "$D/m.key" >"$D/machine/machine.pem"
cp "$D/ca.crt" "$D/machine/ca.crt"
for f in entrypoint.sh otlp-entrypoint.sh health.sh revoked.sh gate.yml grafana.yml otlp.yml lake-store.yml; do
  cp "$ROOT/config/gate/$f" "$D/gate/"
done
cat >"$D/alloy/config.alloy" <<'ALLOY'
otelcol.receiver.otlp "machine" {
  http {
    endpoint = "127.0.0.1:4318"
  }
  output {
    metrics = [otelcol.exporter.prometheus.out.input]
  }
}
otelcol.exporter.prometheus "out" {
  forward_to = []
}
ALLOY
chmod -R a+rX "$D"

HC=(--restart unless-stopped --health-interval 2s --health-timeout 15s --health-retries 3
  --health-start-period 30s -e QD_GATE_HUNG_LIMIT=3 -e QD_GATE_CHECK_EVERY=2)
docker network create "$NET" >/dev/null
docker run -d --name "$P-loki" --network "$NET" --network-alias loki "$STANDIN_IMAGE" --port 3100 >/dev/null
docker run -d --name "$P-mimir" --network "$NET" --network-alias mimir "$STANDIN_IMAGE" --port 9009 >/dev/null
docker run -d --name "$P-gate" --network "$NET" --init --user 10001:10001 "${HC[@]}" \
  --tmpfs /run/qd-gate:uid=10001,gid=10001,mode=0700 \
  --health-cmd "sh /run/qd-gate/entrypoint.sh health" \
  -v "$D/gate:/etc/qd/gate:ro" -v "$D/machine:/run/qd-node:ro" \
  --entrypoint /etc/qd/gate/entrypoint.sh "$GATE_IMAGE" >/dev/null
docker run -d --name "$P-alloy" --network "$NET" --user 10001:10001 \
  -v "$D/alloy:/etc/qd-alloy:ro" "$ALLOY_IMAGE" run --server.http.listen-addr=127.0.0.1:12345 \
  --storage.path=/tmp/alloy /etc/qd-alloy >/dev/null
IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$P-alloy")
docker run -d --name "$P-otlp" --network "container:$P-alloy" --init --user 10001:10001 --read-only "${HC[@]}" \
  --tmpfs /run/qd-gate:uid=10001,gid=10001,mode=0700 -e QD_OTLP_ADDRESS="$IP:4318" \
  --health-cmd "sh /run/qd-gate/otlp-entrypoint.sh health" \
  -v "$D/gate:/etc/qd/gate:ro" -v "$D/machine:/run/qd-node:ro" \
  --entrypoint /etc/qd/gate/otlp-entrypoint.sh "$GATE_IMAGE" >/dev/null

health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null; }
restarts() { docker inspect -f '{{.RestartCount}}' "$1" 2>/dev/null; }
# until_state NAME STATE SECONDS: STATE once reached, else the last one.
until_state() {
  local s i
  for ((i = 0; i < $3; i++)); do
    s=$(health "$1")
    [ "$s" = "$2" ] && break
    sleep 1
  done
  echo "$s"
}
# until_restarted NAME COUNT SECONDS: the restart count once at COUNT.
until_restarted() {
  local n i
  for ((i = 0; i < $3; i++)); do
    n=$(restarts "$1")
    [ "$n" = "$2" ] && break
    sleep 1
  done
  echo "$n"
}
last_check() { docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Output}}{{end}}{{end}}' "$1" | tail -n 2 | tr '\n' ' '; }

# check NAME LABEL UPSTREAM...: the scenarios above for one gate.
check() {
  local g=$1 label=$2 n0 n1 before
  shift 2
  expect "$label: healthy once started" healthy "$(until_state "$g" healthy 40)"
  n0=$(docker logs "$g" 2>&1 | wc -l)
  sleep 12
  n1=$(docker logs "$g" 2>&1 | wc -l)
  expect "$label: lines written over 6 checks" 0 "$((n1 - n0))"

  docker pause "$@" >/dev/null
  expect "$label: upstream frozen → unhealthy" unhealthy "$(until_state "$g" unhealthy 40)"
  case "$(last_check "$g")" in
    *"reaches none"*) ok "$label: says it reaches none of its upstreams" ;;
    *) ko "$label: last check said: $(last_check "$g")" ;;
  esac
  sleep 10
  expect "$label: not restarted for its upstream" 0 "$(restarts "$g")"
  docker unpause "$@" >/dev/null
  expect "$label: upstream back → healthy" healthy "$(until_state "$g" healthy 30)"

  before=$(restarts "$g")
  docker exec "$g" sh -c 'kill -STOP "$(cat /run/qd-gate/traefik.pid)"'
  expect "$label: Traefik stopped → restarted" "$((before + 1))" "$(until_restarted "$g" "$((before + 1))" 60)"
  if docker logs "$g" 2>&1 | grep -q '"level":"error".*no answer through the gate.*Traefik is killed'; then
    ok "$label: one error line says it was killed"
  else
    ko "$label: no error line for the kill"
  fi
  expect "$label: healthy again after the restart" healthy "$(until_state "$g" healthy 40)"

  before=$(restarts "$g")
  docker exec "$g" sh -c 'kill "$(cat /run/qd-gate/watcher.pid)"'
  expect "$label: watcher gone → restarted" "$((before + 1))" "$(until_restarted "$g" "$((before + 1))" 60)"
  expect "$label: healthy again" healthy "$(until_state "$g" healthy 40)"
}

check "$P-gate" gate "$P-loki" "$P-mimir"
check "$P-otlp" otlp-gate "$P-alloy"

# One upstream of two down: the gate still forwards (healthy).
docker stop "$P-loki" >/dev/null
sleep 8
expect "gate: Loki down, Mimir up → still healthy" healthy "$(health "$P-gate")"

[ "$FAILED" = 0 ] && echo "gate health: OK" || exit 1
