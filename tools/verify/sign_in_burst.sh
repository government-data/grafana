#!/bin/bash
# Grafana's sign-in with many people at once (load test of 2026-12-09,
# finding 20: 18 s at the median with 100 people on SQLite's default
# journal, and 500s "user is already added to organization" when one
# person's sign-ins met). grafana.ini keeps SQLite, in WAL mode with a
# writer waiting up to 10 s (`_busy_timeout`) for another.
#
# Runs Grafana 13.2.5 with config/grafana/grafana.ini as compose.yml mounts
# it (no provisioning: nothing here needs Loki or Mimir), behind the gate's
# Traefik with config/gate/grafana.yml and the `grafana` entry point as
# config/gate/entrypoint.sh starts it, and a Node stand-in of the core's
# OIDC provider that also drives the sign-ins (sign-in-burst.mjs, in a Node
# 22 container on the same network). Default waves: 100 people at once,
# once each; 100 new people each signing in twice at the same moment; the
# same 100 once each; 200 sign-ins of 50 new people (4 each at once); the
# same 50 once each; ten people one after the other, each signing in 10
# times at once; 10 new people 10 times each at once; one person without a
# Grafana role. Every sign-in must end signed in (a person's first sign-ins
# at the same moment race in Grafana: the gate sends the loser through the
# sign-in again) but the role-less person's, refused on Grafana's page
# after the gate's two more trips, and the database
# must be in WAL mode. DIRECT=1 signs in at Grafana itself, without the
# gate, as before finding 20's fix: one person's sign-ins at once are
# counted, not failed on. BASELINE=1 also runs SQLite as it was (`type =
# sqlite3` only), for comparison, and does not fail. Invented names and
# keys only. Containers, network, the data volume and the temporary folder
# are named qs-verify-burst-… and removed on exit, also on failure. Run it
# alone, with no build running. KEEP=1 leaves them for a look (remove them
# by hand); SHOW_WHO=1 names the person of each failed sign-in.
#
#   bash tools/verify/sign_in_burst.sh
set -u
export LC_ALL=C
P=qs-verify-burst-grafana
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GRAFANA_IMAGE=grafana/grafana:13.2.5
APP=qd.verify.example
NODE_IMAGE=node:22-alpine
# The gate's image (compose.yml's IMAGE_GATE: traefik v3.7.13).
GATE_IMAGE=traefik@sha256:24841fe2de7304c149343d877d2923b4c8800a38ba015dea9174c23b20e344a0
ISSUER_PORT=${ISSUER_PORT:-18481}
SOLO=""
for i in $(seq 10); do SOLO="$SOLO 1:10:solo$i"; done
WAVES=${WAVES:-"100:1:one 100:2:two 100:1:two 50:4:four 50:1:four$SOLO 10:10:ten 1:1:norole"}
D=$(mktemp -d)

cleanup() {
  docker ps -aq --filter "name=^/$P-" | xargs -r docker rm -f >/dev/null 2>&1
  docker network rm "$P" >/dev/null 2>&1
  docker volume rm "$P-data" >/dev/null 2>&1
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
[ -n "${KEEP:-}" ] || trap cleanup EXIT

for c in rustc cc1plus; do
  pgrep -x "$c" >/dev/null && { echo "a compiler ($c) is running: run this alone"; exit 1; }
done

mkdir -p "$D/s" "$D/prov"
for s in grafana-secret-key grafana-admin-password metrics-password oidc-people-secret; do
  openssl rand -hex 24 >"$D/s/$s"
done
: >"$D/smtp-password"
cp "$ROOT/config/grafana/grafana.ini" "$D/grafana.ini"
cp "$ROOT/config/gate/grafana.yml" "$D/gate-grafana.yml"
cp "$ROOT/config/grafana/sign-in-again.html" "$D/sign-in-again.html"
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
  -v "$D/sign-in-again.html:/usr/share/grafana/public/qd/sign-in-again.html:ro" \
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

# The gate's Grafana front, with entrypoint.sh's flags for its entry point.
BASE=http://gate:3000
STRICT=1
if [ "${DIRECT:-}" = 1 ] || [ "${BASELINE:-}" = 1 ]; then
  BASE=http://grafana:3000 STRICT=0
  echo "DIRECT: sign-ins at Grafana itself, no gate"
else
  docker run -d --name "$P-gate" --network "$P" --network-alias gate --user 10001:10001 \
    -v "$D/gate-grafana.yml:/etc/qd/gate/grafana.yml:ro" "$GATE_IMAGE" \
    --providers.file.filename=/etc/qd/gate/grafana.yml \
    --entrypoints.grafana.address=:3000 --entrypoints.grafana.forwardedHeaders.insecure=true \
    --log.level=ERROR --log.format=json >/dev/null || exit 1
  for _ in $(seq 30); do
    docker run --rm --network "$P" "$NODE_IMAGE" wget -qO- http://gate:3000/grafana/api/health >/dev/null 2>&1 && break
    sleep 1
  done
fi

# shellcheck disable=SC2086  # the waves are words
docker run --rm --name "$P-client" --network "$P" --network-alias issuer \
  -e STRICT="$STRICT" -e SHOW_WHO="${SHOW_WHO:-}" -v "$ROOT/tools/verify/sign-in-burst.mjs:/verify/sign-in-burst.mjs:ro" "$NODE_IMAGE" \
  node /verify/sign-in-burst.mjs "$ISSUER_PORT" "$BASE" $WAVES
RC=$?
echo "== Grafana's warnings and errors during the waves (provisioning's absent folders aside)"
docker logs "$P-grafana" 2>&1 | grep -E '"level":"(warn|error)"' | grep -v '"logger":"provisioning' |
  jq -r '"\(.level) \(.logger // "-"): \(.msg) \(.error // "")"' 2>/dev/null | sort | uniq -c | sort -rn | head -8
# Grafana's sqlstore retries a locked write itself ("Database locked,
# sleeping then retrying", counted); a write that still fails is an error.
RETRIES=$(docker logs "$P-grafana" 2>&1 | grep -c 'Database locked, sleeping then retrying')
BUSY=$(docker logs "$P-grafana" 2>&1 | grep '"level":"error"' | grep -c 'database is locked')
echo "locked writes retried by Grafana: $RETRIES; failed as SQLITE_BUSY: $BUSY"
[ "$BASE" = http://gate:3000 ] && echo "gate's errors: $(docker logs "$P-gate" 2>&1 | grep -c '"level":"error"')"
if [ "${BASELINE:-}" = 1 ]; then echo "BASELINE done"; exit 0; fi
# A write still locked after the busy timeout fails its sign-in; through
# the gate that sign-in is made again, so those are counted, not failed on
# (a few with the host busy, 400 sign-ins at once). Signed in directly they
# fail the run.
if [ "$RC" = 0 ] && [ "$WAL" = yes ] && { [ "$BUSY" = 0 ] || [ "$STRICT" = 1 ]; }; then echo "PASSED"; else
  echo "FAILED"; exit 1
fi
