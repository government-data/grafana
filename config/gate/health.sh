#!/bin/sh
# shellcheck shell=sh
# Sourced by the gates' entrypoints (entrypoint.sh, otlp-entrypoint.sh): the
# containers' healthcheck, `entrypoint.sh health` (its copy in the tmpfs, as
# the lake's gate and proxies run theirs).
#
# It asks the gate's own loopback entry point `health` for each URL given:
# routes that pass the request, as every push is passed, to Loki's and
# Mimir's /ready (the master's `gate`) or to Alloy's OTLP receiver
# (`otlp-gate`), with short forwarding timeouts of their own (gate.yml,
# otlp.yml: `health` transport), and with no access log line. So:
#   - an answer of the upstream (200, Loki's or Mimir's 503 while they
#     start, Alloy's 405 to a GET): the gate forwards; healthy;
#   - Traefik's own 502 or 504 from every URL: the gate answers but reaches
#     none of them (they are down, or the gate lost its network); unhealthy,
#     and nothing more: restarting the gate would not bring them back;
#   - no answer at all within QD_GATE_PROBE_TIMEOUT seconds (4), or the
#     watcher of the certificate and the revoked lists gone: the gate is
#     stuck (a Traefik that hangs instead of exiting) and Docker would never
#     restart it, since it restarts only containers that exit. Counted in
#     the tmpfs; after QD_GATE_HUNG_LIMIT checks in a row (6, about a minute
#     at the healthcheck's 10 s) the check writes one error line to the
#     container's output and kills Traefik (KILL: a stopped or deadlocked
#     process ignores TERM), the container's init then exits and Docker
#     starts it again (`restart: unless-stopped`).
# Before Traefik is started (the machine copy awaited) the check fails and
# counts nothing: the healthcheck's start_period covers that wait.
# What it says goes to Docker's health log alone (`docker inspect`), never to
# the container's output but the one line above: a check that passes writes
# no line anywhere (sdk decision 0027).

# gate_probe URL: the HTTP status of URL's answer, empty when none came.
gate_probe() {
  timeout "$((${QD_GATE_PROBE_TIMEOUT:-4} + 1))" \
    wget -q -S -T "${QD_GATE_PROBE_TIMEOUT:-4}" -O /dev/null "$1" 2>&1 |
    awk '$1 ~ /^HTTP\// { code = $2 } END { print code }'
}

# gate_health DYN COMPONENT URL...: 0 when healthy (see above).
gate_health() {
  dyn=$1
  component=$2
  shift 2
  limit=${QD_GATE_HUNG_LIMIT:-6}
  [ -s "$dyn/traefik.pid" ] || {
    echo "Traefik is not started yet"
    return 1
  }
  answered=0
  reached=0
  said=""
  for url in "$@"; do
    code=$(gate_probe "$url")
    said="$said $url ${code:-none};"
    [ -n "$code" ] || continue
    answered=$((answered + 1))
    case $code in 502 | 504) ;; *) reached=$((reached + 1)) ;; esac
  done
  stuck=""
  [ "$answered" -gt 0 ] || stuck="no answer through the gate within ${QD_GATE_PROBE_TIMEOUT:-4}s"
  if [ -z "$stuck" ] && ! { [ -s "$dyn/watcher.pid" ] && kill -0 "$(cat "$dyn/watcher.pid")" 2>/dev/null; }; then
    stuck="the watcher of the certificate and the revoked lists is gone"
  fi
  if [ -n "$stuck" ]; then
    n=$(($(cat "$dyn/hung" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$dyn/hung"
    echo "$stuck ($n in a row of $limit):$said"
    if [ "$n" -ge "$limit" ]; then
      rm -f "$dyn/hung"
      # Fixed words alone (no quote to escape).
      msg="$stuck, $n checks in a row: Traefik is killed and Docker starts the gate again"
      printf '{"time":"%s","level":"error","component":"%s","msg":"%s"}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$component" "$msg" >/proc/1/fd/2 2>/dev/null || true
      kill -KILL "$(cat "$dyn/traefik.pid")" 2>/dev/null || kill -TERM 1 2>/dev/null
    fi
    return 1
  fi
  rm -f "$dyn/hung"
  if [ "$reached" -eq 0 ]; then
    echo "the gate answers but reaches none of its upstreams:$said"
    return 1
  fi
  return 0
}
