#!/bin/sh
# Alloy's OTLP gate (service `otlp-gate`, on every machine beside `alloy`,
# on the host's network; sdk decision 0034, second and third amendments):
# Traefik run as uid 10001, which owns the module's machine copy
# (QD_MACHINE_DIR: ca.crt, machine.pem, and the node agent's
# revoked-serials and revoked-before).
#
# It waits for the certificate's files, copies otlp.yml (this folder) into
# a tmpfs that Traefik's file provider watches, writes revoked.yml from the
# lists (revoked.sh), and starts Traefik with two entry points:
#   otlp          host.docker.internal:4318 (the host's address on Docker's
#                 bridge, extra_hosts' host-gateway), HTTPS with a client
#                 certificate of the CA not revoked; passed to Alloy's
#                 receiver on 127.0.0.1:4318. Published nowhere: the
#                 machine's containers reach the bridge's address, no other
#                 machine does.
#   revokedcheck  127.0.0.1:9449 on the host's loopback: the check `revoked`
#                 asks; forwarded headers trusted there alone.
#   health        127.0.0.1:9450 on the host's loopback: the healthcheck's
#                 (`otlp-entrypoint.sh health`, health.sh), passed to Alloy's
#                 receiver with no access log line (otlp.yml). A gate that
#                 stops answering there, or whose watcher is gone, is killed
#                 by its healthcheck after a minute and started again by
#                 Docker.
# When the agent renews the copy, or the lists change (looked at every
# QD_GATE_CHECK_EVERY seconds), the files are written again and Traefik
# reads them without a restart. The watcher is detached, a child of the
# container's init (`init: true`).
set -eu
SRC=${QD_GATE_SOURCE:-/run/qd-node}
FROM=${QD_GATE_CONFIG:-/etc/qd/gate/otlp.yml}
DYN=${QD_GATE_DYNAMIC:-/run/qd-gate}
EVERY=${QD_GATE_CHECK_EVERY:-30}
WAIT=${QD_GATE_WAIT:-300}
REVOKED_PORT=${QD_GATE_REVOKED_PORT:-9449}
HEALTH_PORT=${QD_GATE_HEALTH_PORT:-9450}

# `otlp-entrypoint.sh health` (its copy in the tmpfs, beside health.sh's).
if [ "${1:-}" = health ]; then
  # shellcheck source=config/gate/health.sh
  . "$DYN/health.sh"
  gate_health "$DYN" otlp-gate "http://127.0.0.1:$HEALTH_PORT/v1/metrics"
  exit
fi
# shellcheck source=config/gate/revoked.sh
. "${QD_GATE_REVOKED_LIB:-/etc/qd/gate/revoked.sh}"

log() {
  msg=$(printf '%s' "$*" | tr '"\\\n\r\t' "''   ")
  printf '{"time":"%s","level":"%s","component":"otlp-gate","msg":"%s"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${LEVEL:-info}" "$msg" >&2
}
present() { [ -s "$SRC/ca.crt" ] && [ -s "$SRC/machine.pem" ]; }
# What the files are now. Never printed.
fingerprint() { cat "$SRC/ca.crt" "$SRC/machine.pem" 2>/dev/null | sha256sum | cut -d' ' -f1; }

write() {
  cp "$FROM" "$DYN/.otlp.yml.new"
  mv -f "$DYN/.otlp.yml.new" "$DYN/otlp.yml"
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
        LEVEL=warn log "the revoked certificates' lists could not be read again: tried at the next look"
      fi
    fi
    present || continue
    now=$(fingerprint)
    [ "$now" = "$current" ] && continue
    if write; then
      current=$now
      log "the renewed certificate is read again"
    else
      LEVEL=warn log "the renewed certificate could not be read again: tried at the next look"
    fi
  done
}

# The bridge's address of host.docker.internal (extra_hosts), else the name.
ADDRESS=${QD_OTLP_ADDRESS:-}
if [ -z "$ADDRESS" ]; then
  ip=$(awk '$2 == "host.docker.internal" { print $1; exit }' /etc/hosts)
  ADDRESS="${ip:-host.docker.internal}:4318"
fi

waited=0
until present; do
  if [ "$waited" -ge "$WAIT" ]; then
    LEVEL=error log "no ca.crt and machine.pem in $SRC after ${WAIT}s: has the agent made the module's copy?"
    exit 1
  fi
  [ "$waited" = 0 ] && log "waiting for the machine certificate's copy in $SRC"
  sleep 2
  waited=$((waited + 2))
done
mkdir -p "$DYN"
cp "$0" "$DYN/otlp-entrypoint.sh"
cp "${QD_GATE_HEALTH_LIB:-/etc/qd/gate/health.sh}" "$DYN/health.sh"
write
lists=$(revoked_fingerprint "$SRC")
revoked_write "$SRC" "$DYN/revoked.yml" "$REVOKED_PORT"
(watch "$(fingerprint)" "$lists" &
  echo $! >"$DYN/watcher.pid")
# The process the healthcheck kills when it is stuck: this shell, Traefik.
echo $$ >"$DYN/traefik.pid"

exec traefik --providers.file.directory="$DYN" --providers.file.watch=true \
  --entrypoints.otlp.address="$ADDRESS" \
  --entrypoints.revokedcheck.address=127.0.0.1:"$REVOKED_PORT" \
  --entrypoints.revokedcheck.forwardedHeaders.trustedIPs=127.0.0.1/32 \
  --entrypoints.health.address=127.0.0.1:"$HEALTH_PORT" \
  --ping=true --ping.manualRouting=true \
  --log.level="${QD_GATE_LOG_LEVEL:-ERROR}" --log.format=json \
  --accesslog=true --accesslog.format=json \
  --accesslog.filters.statuscodes=400-599 --accesslog.filters.retryattempts=true "$@"
