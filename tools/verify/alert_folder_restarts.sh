#!/bin/bash
# The alert rules' folder survives restarts: Grafana 13.2.5 provisions
# config/grafana/provisioning/alerting/rules.yml (with the module's Mimir
# datasource, unreachable here: provisioning does not query it) and is
# restarted twice. After each start there must be exactly one folder with
# the rules' title, at the root, holding every rule, and no other folder.
# (A title with "/" is read by Grafana 13 as a nested path that it cannot
# find again, so every start used to add one more folder per rule group.)
#
# Invented keys only. The container and the temporary folder are named
# qs-verify-alert-folder… and removed on exit, also on failure. Run it alone,
# with no build running.
#
#   bash tools/verify/alert_folder_restarts.sh
set -u
P=qs-verify-alert-folder
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
GRAFANA_IMAGE=grafana/grafana:13.2.5
RULES=$ROOT/config/grafana/provisioning/alerting/rules.yml
FAILED=0
D=$(mktemp -d)

cleanup() {
  docker rm -f "$P" >/dev/null 2>&1
  case "$D" in /tmp/tmp.*) rm -rf -- "$D" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT TERM

for c in rustc cc1plus; do
  pgrep -x "$c" >/dev/null && { echo "a compiler ($c) is running: run this alone"; exit 1; }
done

mkdir -p "$D/prov/alerting" "$D/prov/datasources" "$D/s"
openssl rand -hex 24 >"$D/s/admin-password"
cp "$RULES" "$D/prov/alerting/rules.yml"
cp "$ROOT/config/grafana/provisioning/datasources/mimir.yml" "$D/prov/datasources/"
chmod -R a+rX "$D"
FOLDER=$(yq -r '.groups[0].folder' "$RULES")
RULE_COUNT=$(yq -r '[.groups[].rules[]] | length' "$RULES")

docker run -d --name "$P" --user 10001:0 \
  -v "$D/prov:/etc/grafana/provisioning:ro" -v "$D/s:/run/s:ro" \
  -e GF_SECURITY_ADMIN_PASSWORD__FILE=/run/s/admin-password \
  "$GRAFANA_IMAGE" >/dev/null || exit 1

api() {
  docker exec "$P" sh -c \
    'curl -sS -u "admin:$(cat /run/s/admin-password)" "http://127.0.0.1:3000$0"' "$1"
}
wait_ready() {
  for _ in $(seq 90); do
    api /api/v1/provisioning/alert-rules 2>/dev/null | jq -e 'length > 0' >/dev/null 2>&1 && return 0
    sleep 2
  done
  echo "[FAIL] Grafana did not provision the rules"; docker logs "$P" 2>&1 | tail -5; exit 1
}

check_once() {
  local folders same uid in_folder
  folders=$(api '/api/search?type=dash-folder&limit=5000')
  same=$(jq --arg t "$FOLDER" '[.[] | select(.title == $t)] | length' <<<"$folders")
  if [ "$same" = 1 ] && [ "$(jq length <<<"$folders")" = 1 ]; then
    echo "[OK  ] $1: one folder, \"$FOLDER\""
  else
    echo "[FAIL] $1: $same folders titled \"$FOLDER\", $(jq length <<<"$folders") in all"
    FAILED=1
  fi
  uid=$(jq -r --arg t "$FOLDER" '[.[] | select(.title == $t)][0].uid' <<<"$folders")
  in_folder=$(api /api/v1/provisioning/alert-rules |
    jq --arg u "$uid" '[.[] | select(.folderUID == $u)] | length')
  if [ "$in_folder" = "$RULE_COUNT" ]; then echo "[OK  ] $1: all $RULE_COUNT rules in it"
  else echo "[FAIL] $1: $in_folder of $RULE_COUNT rules in it"; FAILED=1; fi
}

wait_ready
check_once "first start"
for n in 1 2; do
  docker restart "$P" >/dev/null || exit 1
  wait_ready
  check_once "restart $n"
done

if [ "$FAILED" = 0 ]; then echo "PASSED"; else
  echo "FAILED"; exit 1
fi
