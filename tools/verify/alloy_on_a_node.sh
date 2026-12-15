#!/bin/bash
# Verifies how a node agent runs `alloy` and `otlp-gate` alone on a machine
# that is not the master (decision 0019, point 5; the OTLP gate: sdk decision
# 0034, third amendment): `docker compose up -d alloy otlp-gate` with the
# node's values (QD_MACHINE_NAME, QD_CORE_ADDR, QD_DOCKER_GID, a
# QD_SECRETS_DIR with no file in it) and none of the master's. It shows:
#   - `up alloy otlp-gate` needs neither the edge network (an external network that
#     does not exist here) nor the module's own network: neither is made;
#   - nothing is created under QD_SECRETS_DIR (no empty folder where
#     Grafana's metrics password would be);
#   - the container gets the group QD_DOCKER_GID names;
#   - on the master the password's bind is the module's secrets file.
# compose.yml as it is, with an override that changes only Alloy's image
# (busybox, sleeping: nothing is collected or pushed) and the edge network's
# name. Invented names only, no AWS. The project, its containers, volumes,
# networks and the temporary folder are named qs-verify-node… and removed on
# exit, also on failure. Run it alone, with no build running.
#
#   bash tools/verify/alloy_on_a_node.sh
set -u
export LC_ALL=C
P=qs-verify-node
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
STUB=busybox:1.37.0
FAILED=0
D=$(mktemp -d)
chmod 755 "$D"

cleanup() {
  docker ps -aq --filter "label=com.docker.compose.project=$P" | xargs -r docker rm -f >/dev/null 2>&1
  docker network ls -q --filter "label=com.docker.compose.project=$P" | xargs -r docker network rm >/dev/null 2>&1
  docker volume ls -q --filter "label=com.docker.compose.project=$P" | xargs -r docker volume rm >/dev/null 2>&1
  # Whatever the daemon made under the folder is root's.
  docker run --rm -v "$D:/d" "$STUB" sh -c 'rm -rf /d/secrets' >/dev/null 2>&1
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT

check() { # check <what> <command...>
  local what=$1
  shift
  if "$@"; then
    echo "ok    $what"
  else
    echo "FAIL  $what"
    FAILED=$((FAILED + 1))
  fi
}

cat >"$D/override.yml" <<EOF
services:
  alloy:
    image: $STUB
    entrypoint: ["sleep", "600"]
    command: []
  otlp-gate:
    entrypoint: ["sleep", "600"]
networks:
  edge:
    name: $P-edge-that-does-not-exist
EOF
mkdir -p "$D/machine"
docker pull -q "$STUB" >/dev/null

compose() { # compose <env...> -- <args...>: compose with those values alone
  local vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  # Every IMAGE_* compose.yml reads, as the node agent's .env has them
  # (decision 0013); Alloy's is replaced by the override.
  env -i PATH="$PATH" HOME="$HOME" QD_MACHINE_DIR="$D/machine" \
    IMAGE_GRAFANA="$STUB" IMAGE_LOKI="$STUB" IMAGE_MIMIR="$STUB" \
    IMAGE_ALLOY="$STUB" IMAGE_GATE="$STUB" \
    QD_CORE_NAME=internal.example.test "${vars[@]}" \
    docker compose --project-name "$P" --project-directory "$ROOT" \
    --file "$ROOT/compose.yml" --file "$D/override.yml" "$@"
}

# --- On another machine: the node agent's values alone.
GID=$(stat -c %g /var/run/docker.sock)
NODE=(QD_SECRETS_DIR="$D/secrets" QD_MACHINE_NAME=lake-1 QD_CORE_ADDR=10.80.0.10 QD_DOCKER_GID="$GID")
out=$(compose "${NODE[@]}" -- up -d alloy otlp-gate 2>&1)
code=$?
while IFS= read -r line; do printf '      %s\n' "$line"; done <<<"$out"
check "up -d alloy otlp-gate succeeds on a node" test "$code" -eq 0
check "alloy and otlp-gate run" test "$(docker ps -q --filter "label=com.docker.compose.project=$P" --filter status=running | wc -l)" -eq 2
nets=$(docker network ls -q --filter "label=com.docker.compose.project=$P" | wc -l)
check "no network is made for them" test "$nets" -eq 0
check "nothing is created under QD_SECRETS_DIR" test ! -e "$D/secrets"
cid=$(docker ps -q --filter "label=com.docker.compose.project=$P" --filter "label=com.docker.compose.service=alloy" | head -1)
if [ -n "$cid" ]; then
  groups=$(docker exec "$cid" id -G)
  check "the container has the group $GID (QD_DOCKER_GID)" grep -qw "$GID" <<<"$groups"
  check "the password's path is no folder" docker exec "$cid" test ! -d /run/qd-secrets/metrics-password
fi
compose "${NODE[@]}" -- down --volumes >/dev/null 2>&1

# --- On the master: the agent's values; the bind is the secrets file.
MASTER=(QD_SECRETS_DIR=/opt/government-data/observability/secrets QD_OIDC_PEOPLE_CLIENT_ID=observability)
src=$(compose "${MASTER[@]}" -- config --format json alloy |
  jq -r '.services.alloy.volumes[] | select(.target == "/run/qd-secrets/metrics-password") | .source')
check "on the master the password is the module's secrets file ($src)" \
  test "$src" = /opt/government-data/observability/secrets/metrics-password

echo
if [ "$FAILED" -eq 0 ]; then echo "every check passed"; else echo "$FAILED check(s) failed"; exit 1; fi
