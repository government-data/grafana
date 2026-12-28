#!/bin/bash
# Verifies the module's gate (decision 0019, point 6, the user's ruling (c)
# of 2026-11-30): config/gate/entrypoint.sh and gate.yml as compose.yml
# runs them (Traefik v3.7.13 by digest, uid 10001), in front of a throwaway
# Mimir 3.2.4 and Loki 3.7.9 on plain HTTP, with a throwaway CA whose
# certificates have the installation CA's shape (O=qd, OU=<role>,
# CN=<name>). It shows:
#   - a Mimir read: 200 with a certificate of role `app`, 403 with a `lake`
#     or `worker` one, 403 with a forged X-Forwarded-Tls-Client-Cert-Info;
#   - a Mimir push (remote write, an empty request) and a Loki push
#     accepted from every role;
#   - a Loki read refused (403) to every certificate;
#   - no certificate, or one of another CA, refused at the handshake;
#   - the check's entry point (127.0.0.1:9447) not reachable from the
#     network;
#   - the revoked certificates (sdk decision 0034, third amendment): with
#     no lists every push passes; a serial in revoked-serials and a
#     certificate older than its machine's moment in revoked-before are
#     refused (403) on pushes and reads within the watcher's period, others
#     pass; a moment before the certificate's start lets it through; the
#     revoked check (127.0.0.1:9448) not reachable from the network.
# Invented names and keys only, no AWS. Containers, network and the temporary
# folder are named qs-verify-gate-… and removed on exit, also on failure.
# Run it alone, with no build running.
#
#   bash tools/verify/gate_mimir_read.sh
set -u
export LC_ALL=C
P=qs-verify-gate
NET=$P-net
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GATE_IMAGE=traefik:v3.7.13@sha256:24841fe2de7304c149343d877d2923b4c8800a38ba015dea9174c23b20e344a0
MIMIR_IMAGE=grafana/mimir:3.2.4@sha256:e4ff85d922c7c0a5131576d2659a1b98b3abfd73c92448dccf8ad3a6049a7ed8
LOKI_IMAGE=grafana/loki:3.7.9@sha256:0db216b630ae1f348a1584c67f3cead8b4c1fc839169a39501db664744158e28
CURL_IMAGE=curlimages/curl:8.11.1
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

for proc in rustc cc1plus; do
  if pgrep -x "$proc" >/dev/null; then echo "a build is running ($proc): run this alone"; exit 2; fi
done

# --- A throwaway CA and certificates -------------------------------------------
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
ca ca
ca other
cert app ca "/O=qd/OU=app/CN=$CORE" "DNS:$CORE,DNS:mimir.$CORE,DNS:loki.$CORE"
cert lake ca "/O=qd/OU=lake/CN=lake-1" "DNS:lake-1"
cert worker ca "/O=qd/OU=worker/CN=worker-1" "DNS:worker-1"
cert stranger other "/O=qd/OU=app/CN=$CORE" "DNS:$CORE"
# The module's machine copy, as the agent writes it for uid 10001.
mkdir -p "$D/machine" "$D/gate"
cp "$ROOT/config/gate/entrypoint.sh" "$ROOT/config/gate/gate.yml" "$ROOT/config/gate/revoked.sh" "$ROOT/config/gate/health.sh" "$ROOT/config/gate/grafana.yml" "$D/gate/"
cp "$D/ca.crt" "$D/machine/ca.crt"
cp "$D/app.pem" "$D/machine/machine.pem"
chmod -R a+rX "$D"
# The machine copy is the agent's: writable here for the lists' steps.
chmod 777 "$D/machine"

cat >"$D/mimir.yml" <<'YML'
multitenancy_enabled: false
target: all
server: { http_listen_port: 9009, grpc_listen_address: 127.0.0.1, grpc_listen_port: 9096, log_level: warn }
memberlist: { bind_addr: [127.0.0.1] }
blocks_storage: { backend: filesystem, filesystem: { dir: /data/blocks }, tsdb: { dir: /data/tsdb }, bucket_store: { sync_dir: /data/sync } }
ruler_storage: { backend: filesystem, filesystem: { dir: /data/rules } }
alertmanager_storage: { backend: filesystem, filesystem: { dir: /data/am } }
activity_tracker: { filepath: /data/activity.log }
compactor: { data_dir: /data/compactor, sharding_ring: { instance_addr: 127.0.0.1, kvstore: { store: memberlist } } }
distributor: { ring: { instance_addr: 127.0.0.1, kvstore: { store: memberlist } } }
ingester: { ring: { instance_addr: 127.0.0.1, kvstore: { store: memberlist }, replication_factor: 1 } }
store_gateway: { sharding_ring: { instance_addr: 127.0.0.1, replication_factor: 1 } }
querier: { ring: { instance_addr: 127.0.0.1 } }
query_scheduler: { ring: { instance_addr: 127.0.0.1 } }
ruler: { rule_path: /data/ruler, ring: { instance_addr: 127.0.0.1 } }
frontend: { address: 127.0.0.1 }
usage_stats: { enabled: false }
YML
chmod 644 "$D/mimir.yml"

# --- The stack -------------------------------------------------------------------
docker network create "$NET" >/dev/null
docker run -d --name "$P-mimir" --network "$NET" --network-alias mimir --tmpfs /data:mode=1777 \
  -v "$D/mimir.yml:/etc/mimir/mimir.yml:ro" "$MIMIR_IMAGE" -config.file=/etc/mimir/mimir.yml >/dev/null
docker run -d --name "$P-loki" --network "$NET" --network-alias loki --tmpfs /loki:uid=10001,gid=10001 \
  "$LOKI_IMAGE" -config.file=/etc/loki/local-config.yaml >/dev/null
docker run -d --name "$P-gate" --network "$NET" --network-alias gate --init --user 10001:10001 \
  --tmpfs /run/qd-gate:uid=10001,gid=10001,mode=0700 -e QD_GATE_CHECK_EVERY=2 \
  -v "$D/gate:/etc/qd/gate:ro" -v "$D/machine:/run/qd-node:ro" \
  --entrypoint /etc/qd/gate/entrypoint.sh "$GATE_IMAGE" >/dev/null

# at PORT HOST CERT PATH [CURL OPTION...]: the status (000 when the handshake fails)
at() {
  local port=$1 host=$2 cert=$3 path=$4 c=(--cacert /c/ca.crt)
  shift 4
  [ -n "$cert" ] && c+=(--cert "/c/$cert.pem")
  docker run --rm --network "$NET" -v "$D:/c:ro" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -m 10 \
    --resolve "$host:$port:$(gate_ip)" "${c[@]}" "$@" "https://$host:$port$path"
}
gate_ip() { docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$P-gate"; }
mimir() { at 8443 "mimir.$CORE" "$@"; }
loki() { at 8444 "loki.$CORE" "$@"; }
# An empty remote-write request: the snappy block of no bytes.
printf '\000' >"$D/empty.snappy"
chmod 644 "$D/empty.snappy"
push() {
  mimir "$1" /api/v1/push -X POST --data-binary @/c/empty.snappy \
    -H 'Content-Type: application/x-protobuf' -H 'Content-Encoding: snappy' \
    -H 'X-Prometheus-Remote-Write-Version: 0.1.0'
}
lokipush() {
  local now
  now=$(date +%s%N)
  loki "$1" /loki/api/v1/push -X POST -H 'Content-Type: application/json' \
    --data "{\"streams\":[{\"stream\":{\"vm\":\"qs-verify\"},\"values\":[[\"$now\",\"a line\"]]}]}"
}
Q='/prometheus/api/v1/query?query=up'

for _ in $(seq 60); do
  [ "$(docker inspect -f '{{.State.Running}}' "$P-gate")" = true ] || { ko "the gate stopped: $(docker logs "$P-gate" 2>&1 | tail -3)"; exit 1; }
  [ "$(mimir app /ready)" = 200 ] && break
  sleep 2
done
for _ in $(seq 60); do [ "$(lokipush app)" = 204 ] && break; sleep 2; done
echo "== Traefik $(docker exec "$P-gate" traefik version 2>/dev/null | awk '/^Version/ {print $2}'), gate uid $(docker exec "$P-gate" id -u)"

echo "== Mimir reads: role app only"
expect "app reads a query" 200 "$(mimir app "$Q")"
expect "app reads /ready" 200 "$(mimir app /ready)"
expect "lake reads a query" 403 "$(mimir lake "$Q")"
expect "worker reads a query" 403 "$(mimir worker "$Q")"
expect "lake with a forged certificate header" 403 \
  "$(mimir lake "$Q" -H 'X-Forwarded-Tls-Client-Cert-Info: Subject%3D%22OU%3Dapp%22')"
expect "worker reads with a path that leaves the push path" 403 "$(mimir worker /api/v1/push/../../prometheus/api/v1/query?query=up --path-as-is)"

echo "== Mimir pushes: every role"
expect "app pushes" 200 "$(push app)"
expect "lake pushes" 200 "$(push lake)"
expect "worker pushes" 200 "$(push worker)"

echo "== Loki: pushes from every role, reads from none"
expect "app pushes a line" 204 "$(lokipush app)"
expect "lake pushes a line" 204 "$(lokipush lake)"
expect "worker pushes a line" 204 "$(lokipush worker)"
expect "app reads Loki" 403 "$(loki app '/loki/api/v1/labels')"
expect "lake reads Loki" 403 "$(loki lake '/loki/api/v1/query?query=%7Bvm%3D%22qs-verify%22%7D')"

echo "== Refused at the handshake"
expect "no certificate, Mimir" 000 "$(mimir "" "$Q")"
expect "another CA's app certificate, Mimir" 000 "$(mimir stranger "$Q")"
expect "no certificate, Loki" 000 "$(loki "" /loki/api/v1/push -X POST)"

echo "== The check's entry point"
expect "127.0.0.1:9447 from the network" 000 \
  "$(docker run --rm --network "$NET" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -m 5 "http://$(gate_ip):9447/")"

echo "== Revoked certificates (sdk decision 0034, third amendment)"
serial() { openssl x509 -in "$D/$1.crt" -noout -serial | cut -d= -f2 | tr 'A-F' 'a-f' | sed 's/^\(00\)*//'; }
nb() { date -d "$(openssl x509 -in "$D/$1.crt" -noout -startdate | cut -d= -f2)" +%s; }
# until EXPECTED WHAT CMD...: the status once it is EXPECTED (20 s at most).
until_is() {
  local want=$1 what=$2 got=""
  shift 2
  for _ in $(seq 20); do got=$("$@"); [ "$got" = "$want" ] && break; sleep 1; done
  expect "$what" "$want" "$got"
}
printf '# list\n%s\n' "$(serial lake)" >"$D/machine/revoked-serials"
printf '# moments\n' >"$D/machine/revoked-before"
chmod 644 "$D/machine/revoked-serials" "$D/machine/revoked-before"
until_is 403 "lake's serial listed: its push" push lake
expect "lake's serial listed: its Loki push" 403 "$(lokipush lake)"
expect "app still pushes" 200 "$(push app)"
expect "worker still pushes" 200 "$(push worker)"
printf '# moments\nworker worker-1 %s\napp %s %s\n' "$(($(nb worker) + 3600))" "$CORE" "$(($(nb app) - 3600))" \
  >"$D/machine/revoked-before"
until_is 403 "worker signed again after its certificate started: its push" push worker
expect "worker's Loki push" 403 "$(lokipush worker)"
expect "app's moment before its certificate started: it reads" 200 "$(mimir app "$Q")"
expect "app pushes" 200 "$(push app)"
printf '# none\n' >"$D/machine/revoked-serials"
printf '# none\n' >"$D/machine/revoked-before"
until_is 200 "lists emptied: lake pushes again" push lake
expect "worker pushes again" 200 "$(push worker)"
expect "127.0.0.1:9448 from the network" 000 \
  "$(docker run --rm --network "$NET" "$CURL_IMAGE" -s -o /dev/null -w '%{http_code}' -m 5 "http://$(gate_ip):9448/")"

if [ "$FAILED" = 0 ]; then echo "gate: every check passed"; else
  echo "gate: some checks failed"; docker logs "$P-gate" 2>&1 | tail -5; exit 1
fi
