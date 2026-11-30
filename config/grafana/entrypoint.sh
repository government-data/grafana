#!/bin/sh
# Grafana's entrypoint (decision 0019), run as uid 10001, which owns the
# module's copy of the master's machine certificate: the alerts' webhook
# presents it to the core's internal entry point and verifies the core
# against the installation's CA (contact points generated with those files'
# paths). Grafana reads them when it provisions, at its start; the agent
# restarts the module after it renews the copy.
#
# It checks the agent's values, waits for the machine copy, and copies the
# package's provisioning into a tmpfs, where Grafana reads it
# (GF_PATHS_PROVISIONING, which the image's own value would override in
# grafana.ini):
# without GRAFANA_ALERT_EMAILS or GF_SMTP_ENABLED=true, the mail contact
# point is not provisioned and only the webhook runs (decision 0019,
# point 7). Then the image's own start.
set -eu
SRC=${QD_GRAFANA_MACHINE:-/run/qd-node}
FROM=${QD_GRAFANA_PROVISIONING:-/etc/qd/grafana/provisioning}
NOMAIL=${QD_GRAFANA_WITHOUT_MAIL:-/etc/qd/grafana/without-mail}
DIR=${QD_GRAFANA_RUN:-/run/qd-grafana}
WAIT=${QD_GRAFANA_WAIT:-300}

log() { echo "grafana: $*" >&2; }
for name in QD_OIDC_ISSUER QD_OIDC_HOST QD_OIDC_PEOPLE_CLIENT_ID QD_CORE_NAME; do
  eval "value=\${$name:-}"
  [ -n "$value" ] || { log "no $name in the module's .env: the agent writes it at module add"; exit 1; }
done

waited=0
until [ -s "$SRC/ca.crt" ] && [ -s "$SRC/machine.pem" ]; do
  if [ "$waited" -ge "$WAIT" ]; then
    log "no ca.crt and machine.pem in $SRC after ${WAIT}s: has the agent made the module's copy?"
    exit 1
  fi
  [ "$waited" = 0 ] && log "waiting for the machine certificate's copy in $SRC"
  sleep 2
  waited=$((waited + 2))
done

P=$DIR/provisioning
rm -rf "$P"
cp -R "$FROM" "$P"
# Grafana reads every provisioning kind's folder, and logs an error for one
# that is absent.
mkdir -p "$P/plugins" "$P/alerting"
if [ -n "${GRAFANA_ALERT_EMAILS:-}" ] && [ "${GF_SMTP_ENABLED:-false}" = true ]; then
  log "alerts by mail and webhook"
else
  cp "$NOMAIL/contact-points.yml" "$P/alerting/contact-points.yml"
  log "alerts by webhook only: GRAFANA_ALERT_EMAILS and GF_SMTP_ENABLED=true are not both set"
fi

export GF_PATHS_PROVISIONING="$P"
exec /run.sh "$@"
