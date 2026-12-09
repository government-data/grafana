#!/bin/bash
# Grafana's sign-in with many people at once (load test of 2026-12-09,
# finding 20: 18 s at the median with 100 people on SQLite's default
# journal, and 500s "user is already added to organization" when one
# person's sign-ins met). grafana.ini keeps SQLite, in WAL mode with a
# writer waiting up to 10 s (`_busy_timeout`) for another.
#
# Runs Grafana 13.2.5 with config/grafana/grafana.ini as compose.yml mounts
# it (no provisioning: nothing here needs Loki or Mimir) and a Node stand-in
# of the core's OIDC provider that also drives the sign-ins
# (sign-in-burst.mjs, in a Node 22 container on the same network). Default
# waves: 100 people at once, once each; 100 new people each signing in twice
# at the same moment; the same 100 once each; 200 sign-ins of 50 new people
# (4 each at once); the same 50 once each. Every sign-in of a wave of one
# sign-in per person must end signed in, and the database must be in WAL
# mode; a person's sign-ins at the same moment race in Grafana itself
# (sign-in-burst.mjs): counted, not failed on. BASELINE=1 runs the same
# waves on SQLite as it was (`type = sqlite3` only), for comparison, and
# does not fail. Invented names and keys only. Containers, network, the
# data volume and the temporary folder are named qs-verify-burst-… and
# removed on exit, also on failure. Run it alone, with no build running.
#
#   bash tools/verify/sign_in_burst.sh
set -u
export LC_ALL=C
P=qs-verify-burst-grafana
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GRAFANA_IMAGE=grafana/grafana:13.2.5
APP=qd.verify.example
NODE_IMAGE=node:22-alpine
ISSUER_PORT=${ISSUER_PORT:-18481}
WAVES=${WAVES:-"100:1:one 100:2:two 100:1:two 50:4:four 50:1:four"}
D=$(mktemp -d)

cleanup() {
  docker ps -aq --filter "name=^/$P-" | xargs -r docker rm -f >/dev/null 2>&1
  docker network rm "$P" >/dev/null 2>&1
  docker volume rm "$P-data" >/dev/null 2>&1
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT

for c in rustc cc1plus; do
  pgrep -x "$c" >/dev/null && { echo "a compiler ($c) is running: run this alone"; exit 1; }
done

mkdir -p "$D/s" "$D/prov"
for s in grafana-secret-key grafana-admin-password metrics-password oidc-people-secret; do
  openssl rand -hex 24 >"$D/s/$s"
done
: >"$D/smtp-password"
cp "$ROOT/config/grafana/grafana.ini" "$D/grafana.ini"
if [ "${BASELINE:-}" = 1 ]; then
  awk '/^\[database\]/{print; print "type = sqlite3"; skip=1; next} /^\[/{skip=0} !skip' \
    "$ROOT/config/grafana/grafana.ini" >"$D/grafana.ini"
  echo "BASELINE: SQLite's default journal, no busy timeout"
fi
chmod -R a+rX "$D"

docker network create "$P" >/dev/null || exit 1
docker run -d --name "$P-grafana" --network "$P" --network-alias grafana \
  --user 10001:0 -v "$D/grafana.ini:/etc/grafana/grafana.ini:ro" -v "$P-data:/var/lib/grafana" \
  -v "$D/s:/run/secrets:ro" -v "$D/smtp-password:/run/qd/smtp-password:ro" -v "$D/prov:/prov:ro" \
  -e GF_PATHS_PROVISIONING=/prov -e QD_OIDC_HOST="$APP" \
  -e QD_OIDC_ISSUER="http://issuer:$ISSUER_PORT/api" -e QD_OIDC_PEOPLE_CLIENT_ID=observability \
  "$GRAFANA_IMAGE" >/dev/null || exit 1
for _ in $(seq 90); do
  docker exec "$P-grafana" wget -qO- http://127.0.0.1:3000/grafana/api/health >/dev/null 2>&1 && break
  sleep 2
done
echo "Grafana health: $(docker exec "$P-grafana" wget -qO- http://127.0.0.1:3000/grafana/api/health 2>/dev/null | tr -d '\n ')"
# WAL mode leaves grafana.db-wal beside the database while Grafana runs.
if docker exec "$P-grafana" test -e /var/lib/grafana/grafana.db-wal; then WAL=yes; else WAL=no; fi
echo "SQLite in WAL mode: $WAL"

# shellcheck disable=SC2086  # the waves are words
docker run --rm --name "$P-client" --network "$P" --network-alias issuer \
  -v "$ROOT/tools/verify/sign-in-burst.mjs:/verify/sign-in-burst.mjs:ro" "$NODE_IMAGE" \
  node /verify/sign-in-burst.mjs "$ISSUER_PORT" http://grafana:3000 $WAVES
RC=$?
echo "== Grafana's warnings and errors during the waves (provisioning's absent folders aside)"
docker logs "$P-grafana" 2>&1 | grep -E '"level":"(warn|error)"' | grep -v '"logger":"provisioning' |
  jq -r '"\(.level) \(.logger // "-"): \(.msg) \(.error // "")"' 2>/dev/null | sort | uniq -c | sort -rn | head -8
# Grafana's sqlstore retries a locked write itself ("Database locked,
# sleeping then retrying", counted); a write that still fails is an error.
RETRIES=$(docker logs "$P-grafana" 2>&1 | grep -c 'Database locked, sleeping then retrying')
BUSY=$(docker logs "$P-grafana" 2>&1 | grep '"level":"error"' | grep -c 'database is locked')
echo "locked writes retried by Grafana: $RETRIES; failed as SQLITE_BUSY: $BUSY"
if [ "${BASELINE:-}" = 1 ]; then echo "BASELINE done"; exit 0; fi
if [ "$RC" = 0 ] && [ "$WAL" = yes ] && [ "$BUSY" = 0 ]; then echo "PASSED"; else
  echo "FAILED"; exit 1
fi
