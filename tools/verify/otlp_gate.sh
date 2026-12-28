#!/bin/bash
# Verifies Alloy's OTLP gate (service `otlp-gate`, sdk decision 0034, third
# amendment): config/gate/otlp-entrypoint.sh, otlp.yml and revoked.sh as
# compose.yml runs them (Traefik v3.7.13 by digest, uid 10001), in front of
# Alloy v1.21.3 with the module's receiver on 127.0.0.1:4318 (plain HTTP),
# sharing one network namespace as both share the host's on a machine. A
# throwaway CA whose certificates have the installation CA's shape. It shows:
#   - an OTLP metrics push with a certificate of the CA reaches Alloy (200);
#   - no certificate, or another CA's, refused at the handshake;
#   - another path or method refused (404);
#   - a serial in revoked-serials refused (403) within the watcher's period;
#   - a certificate of a machine in revoked-before that starts earlier
#     refused (403); one that starts after the moment passes;
#   - lists emptied: it passes again; a renewed certificate is presented;
#   - plain HTTP to the gate's address never reaches Alloy; the revoked
#     check (127.0.0.1:9449) not reachable from the network.
# Containers, network and the temporary folder are named qs-verify-otlp-…
# and removed on exit, also on failure.
#
#   bash tools/verify/otlp_gate.sh
set -u
export LC_ALL=C
P=qs-verify-otlp
NET=$P-net
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GATE_IMAGE=traefik:v3.7.13@sha256:24841fe2de7304c149343d877d2923b4c8800a38ba015dea9174c23b20e344a0
ALLOY_IMAGE=grafana/alloy:v1.21.3@sha256:8ab871206bd2d8f89277f53abffee5f452a293980788d52f85fa183a87a505a4
CURL_IMAGE=curlimages/curl:8.11.1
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

ca() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
    -subj "/O=qd/CN=qs verify $1" -addext "basicConstraints=critical,CA:TRUE" \
    -keyout "$D/$1.key" -out "$D/$1.crt" 2>/dev/null
}
cert() { # NAME CA SUBJECT SAN: NAME.pem, the certificate then the key
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "$3" \
    -keyout "$D/$1.key" -out "$D/$1.csr" 2>/dev/null
  printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=%s\n' "$4" >"$D/ext"
  openssl x509 -req -in "$D/$1.csr" -CA "$D/$2.crt" -CAkey "$D/$2.key" -CAcreateserial \
    -extfile "$D/ext" -days 1 -out "$D/$1.crt" 2>/dev/null
  cat "$D/$1.crt" "$D/$1.key" >"$D/$1.pem"
}
serial() { openssl x509 -in "$D/$1.crt" -noout -serial | cut -d= -f2 | tr 'A-F' 'a-f' | sed 's/^\(00\)*//'; }
nb() { date -d "$(openssl x509 -in "$D/$1.crt" -noout -startdate | cut -d= -f2)" +%s; }
ca ca
ca other
cert lake ca "/O=qd/OU=lake/CN=lake-1" "DNS:lake-1"
cert renewed ca "/O=qd/OU=lake/CN=lake-1" "DNS:lake-1"
cert updater ca "/O=qd/OU=updater/CN=updater" "DNS:updater"
cert stranger other "/O=qd/OU=lake/CN=lake-1" "DNS:lake-1"
mkdir -p "$D/machine" "$D/gate" "$D/alloy"
cp "$ROOT/config/gate/otlp-entrypoint.sh" "$ROOT/config/gate/otlp.yml" "$ROOT/config/gate/revoked.sh" "$ROOT/config/gate/health.sh" "$D/gate/"
cp "$D/ca.crt" "$D/machine/ca.crt"
cp "$D/lake.pem" "$D/machine/machine.pem"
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
chmod 777 "$D/machine"

docker network create "$NET" >/dev/null
docker run -d --name "$P-alloy" --network "$NET" --user 10001:10001 \
  -v "$D/alloy:/etc/qd-alloy:ro" "$ALLOY_IMAGE" run --server.http.listen-addr=127.0.0.1:12345 \
  --storage.path=/tmp/alloy /etc/qd-alloy >/dev/null
IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$P-alloy")
docker run -d --name "$P-gate" --network "container:$P-alloy" --init --user 10001:10001 --read-only \
  --tmpfs /run/qd-gate:uid=10001,gid=10001,mode=0700 -e QD_GATE_CHECK_EVERY=2 -e QD_OTLP_ADDRESS="$IP:4318" \
  -v "$D/gate:/etc/qd/gate:ro" -v "$D/machine:/run/qd-node:ro" \
  --entrypoint /etc/qd/gate/otlp-entrypoint.sh "$GATE_IMAGE" >/dev/null

# push CERT [PATH] [METHOD]: the status (000 when the handshake fails)
push() {
  local c=(--cacert /c/ca.crt)
  [ -n "$1" ] && c+=(--cert "/c/$1.pem")
  docker run --rm --network "$NET" -v "$D:/c:ro" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -m 10 \
    --resolve "lake-1:4318:$IP" "${c[@]}" -X "${3:-POST}" -H 'Content-Type: application/json' \
    --data '{"resourceMetrics":[]}' "https://lake-1:4318${2:-/v1/metrics}"
}
until_is() {
  local want=$1 what=$2 got=""
  shift 2
  for _ in $(seq 20); do got=$("$@"); [ "$got" = "$want" ] && break; sleep 1; done
  expect "$what" "$want" "$got"
}

for _ in $(seq 60); do
  [ "$(docker inspect -f '{{.State.Running}}' "$P-alloy")" = true ] || { ko "Alloy stopped: $(docker logs "$P-alloy" 2>&1 | tail -3)"; exit 1; }
  [ "$(docker inspect -f '{{.State.Running}}' "$P-gate")" = true ] || { ko "the gate stopped: $(docker logs "$P-gate" 2>&1 | tail -3)"; exit 1; }
  [ "$(push lake)" = 200 ] && break
  sleep 2
done
echo "== Traefik $(docker exec "$P-gate" traefik version 2>/dev/null | awk '/^Version/ {print $2}'), gate uid $(docker exec "$P-gate" id -u), at $IP:4318"

echo "== A push of the CA's certificate reaches Alloy"
expect "lake pushes metrics" 200 "$(push lake)"
expect "updater pushes metrics" 200 "$(push updater)"
expect "no certificate" 000 "$(push "")"
expect "another CA's certificate" 000 "$(push stranger)"
expect "traces" 404 "$(push lake /v1/traces)"
expect "a GET" 404 "$(push lake /v1/metrics GET)"

echo "== Revoked certificates"
printf '# list\n%s\n' "$(serial updater)" >"$D/machine/revoked-serials"
chmod 644 "$D/machine/revoked-serials"
until_is 403 "updater's serial listed" push updater
expect "lake still pushes" 200 "$(push lake)"
printf '# none\n' >"$D/machine/revoked-serials"
printf '# moments\nlake lake-1 %s\n' "$(($(nb lake) + 3600))" >"$D/machine/revoked-before"
chmod 644 "$D/machine/revoked-before"
until_is 403 "lake-1 signed again after its certificate started" push lake
until_is 200 "updater passes again" push updater
printf '# moments\nlake lake-1 %s\n' "$(($(nb lake) - 3600))" >"$D/machine/revoked-before"
until_is 200 "lake-1's moment before its certificate started: it pushes" push lake

echo "== A renewed machine certificate is presented"
served() {
  echo | openssl s_client -connect "$IP:4318" -servername lake-1 -cert "$D/lake.crt" -key "$D/lake.key" \
    2>/dev/null | openssl x509 -noout -serial 2>/dev/null
}
cp "$D/renewed.pem" "$D/machine/machine.pem"
until_is "$(openssl x509 -in "$D/renewed.crt" -noout -serial)" "the gate presents the renewed certificate" served
expect "lake pushes after the renewal" 200 "$(push lake)"

echo "== Not reachable from the network"
expect "plain HTTP at $IP:4318 never reaches Alloy (no plain router)" 404 \
  "$(docker run --rm --network "$NET" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -m 5 -X POST "http://$IP:4318/v1/metrics")"
expect "the revoked check 127.0.0.1:9449 at $IP" 000 \
  "$(docker run --rm --network "$NET" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -m 5 "http://$IP:9449/")"

if [ "$FAILED" = 0 ]; then echo "otlp-gate: every check passed"; else
  echo "otlp-gate: some checks failed"; docker logs "$P-gate" 2>&1 | tail -5; exit 1
fi
