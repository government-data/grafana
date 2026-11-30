#!/bin/sh
# `prepare`, run once at every start of the module, as root, then ended
# (compose.yml; module.yaml's health.oneshot). Loki's and Mimir's images
# have no shell and read their S3 keys only from their configuration, while
# the agent issues each store's keys as files in the module's secrets/
# (lake-store-<name>-access-key, -secret-key; decision 0019, point 4). So:
#
#   - each template (config/loki/loki.yml, config/mimir/mimir.yml) is
#     written into the volume store-config with its store's keys in place
#     of its @…@ markers, owned by uid 10001, mode 0400, the folder 0500;
#   - Mimir's volume is given to uid 10001 (its image makes no /data).
#
# A key is checked to be the agent's form (base64url) before it is
# written; no key reaches the output, a log or an error.
set -eu
UID_=10001
OUT=${QD_STORE_CONFIG:-/run/qd-store}
TEMPLATES=${QD_STORE_TEMPLATES:-/etc/qd/templates}
SECRETS=${QD_STORE_SECRETS:-/run/secrets}
MIMIR_DATA=${QD_MIMIR_DATA:-/run/qd-volumes/mimir}

fail() { echo "prepare: $*" >&2; exit 1; }

if [ -z "${QD_LAKE_STORE_LOGS:-}" ] || [ -z "${QD_LAKE_STORE_METRICS:-}" ]; then
  fail "no QD_LAKE_STORE_LOGS or QD_LAKE_STORE_METRICS in the module's .env: the agent writes them once the lake's stores are made (quality-sdk agent 0.23.0)"
fi

# key NAME: the secret file's content, checked; never printed.
key() {
  f=$SECRETS/$1
  [ -s "$f" ] || fail "no $1 among the module's secrets"
  v=$(cat "$f")
  case "$v" in
    *[!A-Za-z0-9_-]*) fail "$1 is not in the agent's form" ;;
  esac
  printf '%s' "$v"
}

# render TEMPLATE STORE: TEMPLATE with STORE's keys, into OUT.
render() {
  upper=$(echo "$2" | tr '[:lower:]' '[:upper:]')
  access=$(key "lake-store-$2-access-key")
  secret=$(key "lake-store-$2-secret-key")
  grep -q "@${upper}_ACCESS_KEY@" "$TEMPLATES/$1" || fail "$1 has no @${upper}_ACCESS_KEY@"
  (
    umask 077
    sed -e "s|@${upper}_ACCESS_KEY@|$access|" -e "s|@${upper}_SECRET_KEY@|$secret|" \
      "$TEMPLATES/$1" >"$OUT/.$1.new"
  )
  chown "$UID_:$UID_" "$OUT/.$1.new"
  chmod 0400 "$OUT/.$1.new"
  mv -f "$OUT/.$1.new" "$OUT/$1"
}

mkdir -p "$OUT"
chown "$UID_:$UID_" "$OUT"
chmod 0700 "$OUT"
render loki.yml logs
render mimir.yml metrics
chmod 0500 "$OUT"

if [ -d "$MIMIR_DATA" ] && [ "$(stat -c %u "$MIMIR_DATA")" != "$UID_" ]; then
  chown -R "$UID_:$UID_" "$MIMIR_DATA"
fi
echo "prepare: Loki's and Mimir's configuration written, Mimir's volume is uid $UID_'s" >&2
