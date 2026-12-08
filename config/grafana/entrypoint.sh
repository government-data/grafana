#!/bin/sh
# Grafana's entrypoint (decision 0019), run as uid 10001, which owns the
# module's copy of the master's machine certificate: the alerts' webhook
# presents it to the core's internal entry point and verifies the core
# against the installation's CA (contact points generated with those files'
# paths). Grafana reads them when it provisions, at its start, and the
# core takes only the serial in use: after a renewal (every 8 hours) the
# core would refuse every alert. So a watcher looks at the copy every
# QD_GRAFANA_CHECK_EVERY seconds and, when it changed, stops Grafana (PID
# 1, TERM), which Docker starts again (`restart: unless-stopped`) on the
# new files. Nothing else of the module restarts.
#
# It checks the agent's values, waits for the machine copy, and copies the
# package's provisioning into a tmpfs, where Grafana reads it
# (GF_PATHS_PROVISIONING, which the image's own value would override in
# grafana.ini):
# the agent's QD_MAIL_* (Settings → Mail of the core) taken as GF_SMTP_*
# and GRAFANA_ALERT_EMAILS when it wrote them; then,
# without GRAFANA_ALERT_EMAILS or GF_SMTP_ENABLED=true, the mail contact
# point is not provisioned and only the webhook runs (decision 0019,
# point 7). The platform's time zone (the agent's QD_TIMEZONE, Settings →
# Platform of the core) is Grafana's default for every person and
# dashboard, and the alert mail's times are in it (the template's
# @QD_TIMEZONE@); without it, the browser's and UTC. Then the image's own
# start.
set -eu
SRC=${QD_GRAFANA_MACHINE:-/run/qd-node}
FROM=${QD_GRAFANA_PROVISIONING:-/etc/qd/grafana/provisioning}
NOMAIL=${QD_GRAFANA_WITHOUT_MAIL:-/etc/qd/grafana/without-mail}
DIR=${QD_GRAFANA_RUN:-/run/qd-grafana}
WAIT=${QD_GRAFANA_WAIT:-300}
EVERY=${QD_GRAFANA_CHECK_EVERY:-30}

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

if [ "${QD_MAIL_ENABLED:-}" = true ]; then
  export GF_SMTP_ENABLED=true GF_SMTP_HOST="$QD_MAIL_HOST" GF_SMTP_USER="${QD_MAIL_USER:-}" \
    GF_SMTP_FROM_ADDRESS="$QD_MAIL_FROM_ADDRESS" GRAFANA_ALERT_EMAILS="${QD_MAIL_ALERT_EMAILS:-}"
  [ -n "${QD_MAIL_FROM_NAME:-}" ] && export GF_SMTP_FROM_NAME="$QD_MAIL_FROM_NAME"
  # Implicit TLS is Grafana's on port 465 whatever the policy.
  case "${QD_MAIL_SECURITY:-}" in
    none) export GF_SMTP_STARTTLS_POLICY=NoStartTLS ;;
    starttls) export GF_SMTP_STARTTLS_POLICY=MandatoryStartTLS ;;
    tls)
      export GF_SMTP_STARTTLS_POLICY=OpportunisticStartTLS
      case "$QD_MAIL_HOST" in *:465) ;; *) log "Settings → Mail asks for TLS on a port other than 465: Grafana uses implicit TLS on 465 only" ;; esac ;;
  esac
  log "mail from the core's Settings → Mail (${QD_MAIL_HOST})"
fi

P=$DIR/provisioning
rm -rf "$P"
cp -R "$FROM" "$P"
case "${QD_TIMEZONE:-}" in
  "") zone=UTC; export GF_DATE_FORMATS_DEFAULT_TIMEZONE=browser ;;
  *[!A-Za-z0-9/_+-]*) log "QD_TIMEZONE is not a zone's name: browser and UTC"; zone=UTC; export GF_DATE_FORMATS_DEFAULT_TIMEZONE=browser ;;
  *) zone=$QD_TIMEZONE; export GF_DATE_FORMATS_DEFAULT_TIMEZONE="$QD_TIMEZONE"; log "times in the platform's zone, $QD_TIMEZONE" ;;
esac
sed "s|@QD_TIMEZONE@|$zone|g" "$FROM/alerting/templates.yml" >"$P/alerting/templates.yml"
# Grafana reads every provisioning kind's folder, and logs an error for one
# that is absent.
mkdir -p "$P/plugins" "$P/alerting"
if [ -n "${GRAFANA_ALERT_EMAILS:-}" ] && [ "${GF_SMTP_ENABLED:-false}" = true ]; then
  log "alerts by mail and webhook"
else
  cp "$NOMAIL/contact-points.yml" "$P/alerting/contact-points.yml"
  log "alerts by webhook only: GRAFANA_ALERT_EMAILS and GF_SMTP_ENABLED=true are not both set"
fi

# What the agent's files are now. Never printed.
fingerprint() { cat "$SRC/ca.crt" "$SRC/machine.pem" 2>/dev/null | sha256sum | cut -d' ' -f1; }
watch() {
  first=$1
  while sleep "$EVERY"; do
    now=$(fingerprint)
    [ "$now" = "$first" ] && continue
    log "the machine certificate was renewed: Grafana restarts to read it"
    kill -TERM 1
    return
  done
}
(watch "$(fingerprint)" &)

export GF_PATHS_PROVISIONING="$P"
exec /run.sh "$@"
