#!/bin/sh
# The gate's entrypoint (decision 0019, point 6): Traefik in front of Loki
# and Mimir, run as uid 10001, which owns the module's copy of the master's
# machine certificate (QD_MACHINE_DIR: ca.crt, machine.pem, the certificate
# then the key).
#
# It waits for those files, copies gate.yml and grafana.yml (this folder,
# mounted from the package) into a tmpfs that Traefik's file provider
# watches, and starts Traefik with these entry points:
#   mimir       :8443, mimir.<internal>, passed through by the core
#   loki        :8444, loki.<internal>, the same way
#   grafana     :3000, plain HTTP on the edge network: the core's route to
#               /grafana (module.yaml), passed to Grafana (grafana.yml).
#               Forwarded headers are taken as the core's Traefik wrote
#               them, as Grafana took them before the gate was in front.
#   mimircheck  127.0.0.1:9447, the gate's own loopback, never published:
#               the check `mimir-app-only` asks (gate.yml). Forwarded
#               headers are trusted there alone, so the certificate header
#               it reads is the one the gate itself wrote.
#   lakestore   :9100, plain HTTP on the module's own network: Mimir's
#               store in the lake, passed to the lake's gate with the
#               machine certificate (lake-store.yml), so that a renewal
#               reaches Mimir's uploads without restarting it.
#   revokedcheck  127.0.0.1:9448, the same way: the check `revoked` asks
#               (revoked.sh writes its routes, revoked.yml, from the node
#               agent's lists in the machine copy, again when they change):
#               every push and read refuses a certificate the installation
#               revoked (sdk decision 0034, second and third amendments).
#   health      127.0.0.1:9445, the same way: the healthcheck's
#               (`entrypoint.sh health`, health.sh), passed to Loki's and
#               Mimir's /ready with no access log line (gate.yml). A gate
#               that stops answering there, or whose watcher is gone, is
#               killed by its healthcheck after a minute and started again
#               by Docker.
# Traefik reads a certificate's file again when it reads the configuration
# that names it: when the agent renews the copy (looked at every
# QD_GATE_CHECK_EVERY seconds), the file is written again. The watcher is
# detached, a child of the container's init (`init: true`).
set -eu
SRC=${QD_GATE_SOURCE:-/run/qd-node}
FROM=${QD_GATE_CONFIG:-/etc/qd/gate/gate.yml}
GRAFANA_FROM=${QD_GATE_GRAFANA:-/etc/qd/gate/grafana.yml}
LAKE_FROM=${QD_GATE_LAKE_STORE:-/etc/qd/gate/lake-store.yml}
DYN=${QD_GATE_DYNAMIC:-/run/qd-gate}
EVERY=${QD_GATE_CHECK_EVERY:-30}
WAIT=${QD_GATE_WAIT:-300}
HEALTH_PORT=${QD_GATE_HEALTH_PORT:-9445}

# `entrypoint.sh health` (its copy in the tmpfs, beside health.sh's).
if [ "${1:-}" = health ]; then
  # shellcheck source=config/gate/health.sh
  . "$DYN/health.sh"
  gate_health "$DYN" gate "http://127.0.0.1:$HEALTH_PORT/loki/ready" \
    "http://127.0.0.1:$HEALTH_PORT/mimir/ready"
  exit
fi

REVOKED_PORT=${QD_GATE_REVOKED_PORT:-9448}
# shellcheck source=config/gate/revoked.sh
. "${QD_GATE_REVOKED_LIB:-/etc/qd/gate/revoked.sh}"

log() { echo "gate: $*" >&2; }
present() { [ -s "$SRC/ca.crt" ] && [ -s "$SRC/machine.pem" ]; }
# What the files are now. Never printed.
fingerprint() { cat "$SRC/ca.crt" "$SRC/machine.pem" 2>/dev/null | sha256sum | cut -d' ' -f1; }

write() {
  cp "$FROM" "$DYN/.gate.yml.new"
  mv -f "$DYN/.gate.yml.new" "$DYN/gate.yml"
  # Mimir's way to the lake, once the lake is known (lake-store.yml).
  if [ -n "${QD_LAKE_GATE:-}" ] && [ -n "${QD_LAKE_NAME:-}" ]; then
    cp "$LAKE_FROM" "$DYN/.lake-store.yml.new"
    mv -f "$DYN/.lake-store.yml.new" "$DYN/lake-store.yml"
  fi
}

watch() {
  current=$1
  lists=$2
  while sleep "$EVERY"; do
    now=$(revoked_fingerprint "$SRC")
    if [ "$now" != "$lists" ]; then
      if revoked_write "$SRC" "$DYN/revoked.yml" "$REVOKED_PORT"; then
        lists=$now
        log "the revoked certificates' lists are read again"
      else
        log "the revoked certificates' lists could not be read again: tried at the next look"
      fi
    fi
    present || continue
    now=$(fingerprint)
    [ "$now" = "$current" ] && continue
    write
    current=$now
    log "the renewed certificate is read again"
  done
}

waited=0
until present; do
  if [ "$waited" -ge "$WAIT" ]; then
    log "no ca.crt and machine.pem in $SRC after ${WAIT}s: has the agent made the module's copy?"
    exit 1
  fi
  [ "$waited" = 0 ] && log "waiting for the machine certificate's copy in $SRC"
  sleep 2
  waited=$((waited + 2))
done
mkdir -p "$DYN"
cp "$0" "$DYN/entrypoint.sh"
cp "${QD_GATE_HEALTH_LIB:-/etc/qd/gate/health.sh}" "$DYN/health.sh"
cp "$GRAFANA_FROM" "$DYN/.grafana.yml.new"
mv -f "$DYN/.grafana.yml.new" "$DYN/grafana.yml"
write
lists=$(revoked_fingerprint "$SRC")
revoked_write "$SRC" "$DYN/revoked.yml" "$REVOKED_PORT"
(watch "$(fingerprint)" "$lists" &
  echo $! >"$DYN/watcher.pid")
# The process the healthcheck kills when it is stuck: this shell, Traefik.
echo $$ >"$DYN/traefik.pid"

exec traefik --providers.file.directory="$DYN" --providers.file.watch=true \
  --entrypoints.mimir.address=:8443 \
  --entrypoints.loki.address=:8444 \
  --entrypoints.lakestore.address=:9100 \
  --entrypoints.lakestore.transport.respondingTimeouts.readTimeout=0s \
  --entrypoints.grafana.address=:3000 --entrypoints.grafana.forwardedHeaders.insecure=true \
  --entrypoints.mimircheck.address=127.0.0.1:9447 \
  --entrypoints.mimircheck.forwardedHeaders.trustedIPs=127.0.0.1/32 \
  --entrypoints.revokedcheck.address=127.0.0.1:"$REVOKED_PORT" \
  --entrypoints.revokedcheck.forwardedHeaders.trustedIPs=127.0.0.1/32 \
  --entrypoints.health.address=127.0.0.1:"$HEALTH_PORT" \
  --ping=true --ping.manualRouting=true \
  --log.level="${QD_GATE_LOG_LEVEL:-ERROR}" --log.format=json \
  --accesslog=true --accesslog.format=json \
  --accesslog.filters.statuscodes=400-599 --accesslog.filters.retryattempts=true "$@"
