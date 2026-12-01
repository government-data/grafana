#!/bin/bash
# Grafana framed in the core's shell (the user's ruling of 2026-12-01: every
# module's page opens inside the core's frame, /apps/<id>): its pages may be
# framed by the same origin and no other, and its sign-in with the core
# completes inside the frame.
#
# Runs Grafana 13.2.5 with config/grafana/grafana.ini as compose.yml mounts
# it (no provisioning: nothing here needs Loki or Mimir), behind a Traefik
# v3.6.25 stand-in of the core's route (`PathPrefix(/grafana/)`, TLS, the
# core's `module-headers` middleware: X-Frame-Options SAMEORIGIN). A Node
# stand-in of the core (framed-standin.mjs) is its OIDC provider (a session
# cookie SameSite=Strict, as the core's) and its shell page, and drives a
# headless Chromium: signed in to the core at the top level, the shell frames
# /grafana/, and the frame must end signed in. It also prints Grafana's
# framing headers. Needs Node 22 or later and Chromium (CHROMIUM).
# Invented names and keys only. Containers, network and the temporary folder
# are named qs-verify-framed-… and removed on exit, also on failure. Run it
# alone, with no build running.
#
#   bash tools/verify/framed_sign_in.sh
set -u
export LC_ALL=C
P=qs-verify-framed-grafana
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GRAFANA_IMAGE=grafana/grafana:13.2.5
TRAEFIK_IMAGE=traefik:v3.6.25
APP=qd.verify.example
HTTPS_PORT=${HTTPS_PORT:-18443}
ISSUER_PORT=${ISSUER_PORT:-18480}
ORIGIN=https://$APP:$HTTPS_PORT
FAILED=0
D=$(mktemp -d)

cleanup() {
  docker ps -aq --filter "name=^/$P-" | xargs -r docker rm -f >/dev/null 2>&1
  docker network rm "$P" >/dev/null 2>&1
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT

for c in rustc cc1plus; do
  pgrep -x "$c" >/dev/null && { echo "a compiler ($c) is running: run this alone"; exit 1; }
done

mkdir -p "$D/s" "$D/dyn" "$D/prov"
for s in grafana-secret-key grafana-admin-password metrics-password oidc-people-secret; do
  openssl rand -hex 24 >"$D/s/$s"
done
: >"$D/smtp-password"
# A copy Grafana's uid can read, whatever this checkout's umask.
cp "$ROOT/config/grafana/grafana.ini" "$D/grafana.ini"
cat >"$D/dyn/routes.yml" <<YML
http:
  middlewares:
    module-headers:
      headers:
        customFrameOptionsValue: "SAMEORIGIN"
        contentTypeNosniff: true
  routers:
    grafana: { rule: "Host(\`$APP\`) && PathPrefix(\`/grafana/\`)", entryPoints: [websecure], tls: {}, service: grafana, middlewares: [module-headers] }
    core: { rule: "Host(\`$APP\`)", entryPoints: [websecure], tls: {}, service: core, priority: 1 }
  services:
    grafana: { loadBalancer: { servers: [{ url: "http://grafana:3000" }] } }
    core: { loadBalancer: { servers: [{ url: "http://issuer:$ISSUER_PORT" }] } }
YML
chmod -R a+rX "$D"

docker network create "$P" >/dev/null || exit 1
docker run -d --name "$P-traefik" --network "$P" --add-host issuer:host-gateway \
  -p "127.0.0.1:$HTTPS_PORT:443" -v "$D/dyn:/dyn:ro" "$TRAEFIK_IMAGE" \
  --entryPoints.websecure.address=:443 --providers.file.directory=/dyn --log.level=ERROR >/dev/null
docker run -d --name "$P-grafana" --network "$P" --network-alias grafana --add-host issuer:host-gateway \
  --user 10001:0 -v "$D/grafana.ini:/etc/grafana/grafana.ini:ro" \
  -v "$D/s:/run/secrets:ro" -v "$D/smtp-password:/run/qd/smtp-password:ro" -v "$D/prov:/prov:ro" \
  -e GF_PATHS_PROVISIONING=/prov -e QD_OIDC_HOST="$APP:$HTTPS_PORT" \
  -e QD_OIDC_ISSUER="$ORIGIN/api" -e QD_OIDC_PEOPLE_CLIENT_ID=observability \
  -e GF_AUTH_GENERIC_OAUTH_TOKEN_URL="http://issuer:$ISSUER_PORT/api/oauth/token" \
  -e GF_AUTH_GENERIC_OAUTH_API_URL="http://issuer:$ISSUER_PORT/api/oauth/userinfo" \
  "$GRAFANA_IMAGE" >/dev/null || exit 1
for _ in $(seq 60); do
  docker exec "$P-grafana" wget -qO- http://127.0.0.1:3000/grafana/api/health >/dev/null 2>&1 && break
  sleep 2
done

echo "== Grafana's framing headers, through the route"
HEADERS=$(curl -ksS -o /dev/null -D - --resolve "$APP:$HTTPS_PORT:127.0.0.1" "$ORIGIN/grafana/login" |
  tr -d '\r' | grep -i -E '^(x-frame-options|content-security-policy|set-cookie):' | sed 's/=[^;]*;/=…;/')
echo "$HEADERS"
XFO=$(echo "$HEADERS" | grep -ic '^x-frame-options: SAMEORIGIN$')
OTHER=$(echo "$HEADERS" | grep -i '^x-frame-options:' | grep -vic 'SAMEORIGIN$')
if [ "$XFO" -ge 1 ] && [ "$OTHER" = 0 ]; then echo "[OK  ] X-Frame-Options SAMEORIGIN only"
else echo "[FAIL] X-Frame-Options is not SAMEORIGIN alone"; FAILED=1; fi

echo "== Signed in inside the shell's frame"
CHECK="w.location.pathname.startsWith('/grafana/') && w.grafanaBootData && w.grafanaBootData.user.isSignedIn"
if STANDIN_CLAIMS='{"grafana_role":["Viewer"]}' \
  node "$ROOT/tools/verify/framed-standin.mjs" "$ISSUER_PORT" "$ORIGIN" /grafana/ "$CHECK"; then
  echo "[OK  ] the frame ends on Grafana, signed in"
else
  echo "[FAIL] the frame did not end on Grafana signed in"; FAILED=1
  docker logs "$P-grafana" 2>&1 | grep -i -E 'oauth|error' | tail -5
fi

if [ "$FAILED" = 0 ]; then echo "PASSED"; else
  echo "FAILED"; exit 1
fi
