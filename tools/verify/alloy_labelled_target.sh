#!/bin/bash
# Verifies how the module's Alloy finds a labelled container that sits on
# several internal networks only, as the core's API does (backend, api,
# catalog: all `internal: true`; decision 0019, point 5, and the core's
# labelled metrics port). It shows:
#   - config.alloy's `labelled` relabel keeps one target for it (one
#     address of one of its networks), so its series are not doubled;
#   - Alloy on the host's network reaches that address on an internal
#     network: the scrape is up.
# The discovery and relabel blocks are read from config/alloy/config.alloy
# as they are; the scrape here is plain HTTP to a busybox httpd serving a
# fixed /metrics, nothing is pushed (the remote write points at nothing).
# Alloy's API listens on the host's loopback on a free port. Containers and
# networks are named qs-verify-labelled… and removed on exit, also on
# failure. Run it alone, with no build running.
#
#   bash tools/verify/alloy_labelled_target.sh
set -u
export LC_ALL=C
P=qs-verify-labelled
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
ALLOY=${ALLOY_IMAGE:-grafana/alloy:v1.21.3}
STUB=busybox:1.37.0
FAILED=0
D=$(mktemp -d)
chmod 755 "$D"

cleanup() {
  docker ps -aq --filter "name=^$P-" | xargs -r docker rm -f >/dev/null 2>&1
  for n in a b c; do docker network rm "$P-$n" >/dev/null 2>&1; done
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT

ok() { printf '[OK  ] %s\n' "$*"; }
ko() {
  printf '[FAIL] %s\n' "$*"
  FAILED=1
}
expect() { if [ "$2" = "$3" ]; then ok "$1: $3"; else ko "$1: expected '$2', got '$3'"; fi; }

# The two blocks, as config.alloy has them.
block() { awk -v h="$1" '$0 == h {p=1} p {print} p && /^}/ {exit}' "$ROOT/config/alloy/config.alloy"; }
{
  block 'discovery.docker "containers" {'
  block 'discovery.relabel "labelled" {'
  cat <<'EOF'
prometheus.scrape "labelled" {
  targets         = discovery.relabel.labelled.output
  scrape_interval = "2s"
  scrape_timeout  = "1s"
  forward_to      = [prometheus.remote_write.nowhere.receiver]
}

prometheus.remote_write "nowhere" {
  endpoint {
    url = "http://127.0.0.1:1/api/v1/push"
  }
}
EOF
} >"$D/config.alloy"
chmod 644 "$D/config.alloy"
expect "both blocks read from config.alloy" "2" "$(grep -c '^discovery\.' "$D/config.alloy")"

for n in a b c; do docker network create --internal "$P-$n" >/dev/null || exit 1; done
mkdir -p "$D/www"
printf '# TYPE qd_verify gauge\nqd_verify 1\n' >"$D/www/metrics"
chmod -R a+rX "$D/www"
docker create --name "$P-target" --network "$P-a" \
  --label com.docker.compose.project=government-data --label com.docker.compose.service=api \
  --label qd.metrics.port=9464 --label qd.metrics.path=/metrics \
  -v "$D/www:/www:ro" "$STUB" httpd -f -p 9464 -h /www >/dev/null || exit 1
docker network connect "$P-b" "$P-target" && docker network connect "$P-c" "$P-target" || exit 1
docker start "$P-target" >/dev/null || exit 1

PORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
docker run -d --name "$P-alloy" --network host --user 0 \
  -v /var/run/docker.sock:/var/run/docker.sock:ro -v "$D/config.alloy:/etc/alloy/config.alloy:ro" \
  "$ALLOY" run --server.http.listen-addr="127.0.0.1:$PORT" --storage.path=/tmp/alloy /etc/alloy/config.alloy >/dev/null || exit 1

api() { curl -fsS "http://127.0.0.1:$PORT/api/v0/web/components/$1" 2>/dev/null; }
targets=""
for _ in $(seq 1 30); do
  targets=$(api discovery.relabel.labelled | python3 -I -c '
import json, sys
c = json.load(sys.stdin)
out = next((e["value"]["value"] for e in c.get("exports", []) if e["name"] == "output"), [])
print(" ".join(sorted(next(f["value"]["value"] for f in t["value"] if f["key"] == "__address__") for t in out)))' 2>/dev/null)
  [ -n "$targets" ] && break
  sleep 1
done
ips=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}:9464 {{end}}' "$P-target" | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//')
echo "   the container's addresses: $ips"
echo "   the relabel's targets:     $targets"
expect "targets kept for a container on three networks" "1" "$(wc -w <<<"$targets")"
case " $ips " in *" $targets "*) ok "the target is one of the container's addresses" ;; *) ko "the target $targets is none of $ips" ;; esac

health=""
for _ in $(seq 1 20); do
  health=$(api prometheus.scrape.labelled | python3 -I -c '
import json, sys
c = json.load(sys.stdin)
print(json.dumps(c.get("debugInfo", [])))' 2>/dev/null)
  case "$health" in *'"up"'*) break ;; esac
  sleep 1
done
up=$(grep -o '"up"' <<<"$health" | wc -l)
echo "   scrape debug: $(head -c 600 <<<"$health")"
expect "targets scraped up from the host's network" "1" "$up"

docker logs "$P-alloy" 2>&1 | grep -i 'level=error' | head -3
if [ "$FAILED" -eq 0 ]; then echo "every check passed"; else echo "a check failed"; exit 1; fi
