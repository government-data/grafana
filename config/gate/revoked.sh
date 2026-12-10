#!/bin/sh
# shellcheck shell=sh
# Sourced by the gates' entrypoints (entrypoint.sh, otlp-entrypoint.sh): the
# installation's revoked certificates as Traefik routes (sdk decision 0034,
# second and third amendments). The node agent keeps two lists beside the
# machine's certificate, which the module's machine copy carries:
#
#   revoked-serials   a comment line, then one serial per line, lowercase
#                     hex of whole bytes (core node-agent/src/revoked.rs);
#   revoked-before    a comment line, then `<role> <machine> <unix seconds>`:
#                     a machine the core signed again on the spot (a restored
#                     master's machine and agent), whose certificates that
#                     start earlier are revoked, also one the core never
#                     knew (a renewal between the restored copy and the loss).
#
# Traefik checks a client certificate against the CA alone. These routes add
# the lists: the middleware `cert-start` writes the verified certificate's
# subject, serial (decimal) and notBefore (NB, Unix seconds) in
# X-Forwarded-Tls-Client-Cert-Info, over whatever came; `revoked` asks the
# entry point `revokedcheck` on the gate's own loopback with that header
# alone, whose router `revoked-refused` answers 403 when the header names a
# listed serial or a certificate of a listed machine that starts before its
# moment, and `revoked-passed` 200 otherwise. A rule cannot read the
# certificate itself: Traefik writes the header only in a middleware, after
# routing (as `mimir-app-only` in gate.yml).
#
# No list (a core older than them) or empty lists: everything passes, as
# before. A serial or a moment that does not read is left out (the node
# agent writes them normalised). The routes are written again whenever a
# list changes (revoked_fingerprint), within the watcher's period.

# What the lists are now. Never printed.
revoked_fingerprint() {
  cat "$1/revoked-serials" "$1/revoked-before" 2>/dev/null | sha256sum | cut -d' ' -f1
}

# The header pattern naming every revoked certificate in the lists of
# folder $1 (Go's RE2, on the header as Traefik writes it, URL-encoded:
# Subject%3D%22O%3Dqd%2COU%3D<role>%2CCN%3D<name>%22%3BSerialNumber%3D%22<decimal>%22%3BNB%3D%22<seconds>%22);
# empty when the lists name none.
revoked_pattern() {
  {
    [ -r "$1/revoked-serials" ] && sed 's/^/S /' "$1/revoked-serials"
    [ -r "$1/revoked-before" ] && sed 's/^/B /' "$1/revoked-before"
  } | awk '
    # A hex serial in decimal (Traefik writes serials in decimal), digit
    # by digit: serials are up to 20 bytes, past a double`s precision.
    function dec(h,   n, d, i, v, j, x, carry, out) {
      n = 1; d[1] = 0
      for (i = 1; i <= length(h); i++) {
        v = index("0123456789abcdef", substr(h, i, 1)) - 1
        if (v < 0) return ""
        carry = v
        for (j = 1; j <= n; j++) { x = d[j] * 16 + carry; d[j] = x % 10; carry = int(x / 10) }
        while (carry > 0) { n++; d[n] = carry % 10; carry = int(carry / 10) }
      }
      out = ""
      for (j = n; j >= 1; j--) out = out d[j]
      sub(/^0+/, "", out)
      return out == "" ? "0" : out
    }
    # A pattern for the whole numbers below n (decimal, no leading zero).
    function below(n,   L, i, c, re, alts) {
      L = length(n); alts = ""
      if (L > 1) alts = "[0-9]{1," (L - 1) "}"
      for (i = 1; i <= L; i++) {
        c = substr(n, i, 1) + 0
        if (c == 0) continue
        re = substr(n, 1, i - 1) "[0-" (c - 1) "]"
        if (L - i > 0) re = re "[0-9]{" (L - i) "}"
        alts = alts == "" ? re : alts "|" re
      }
      return alts
    }
    BEGIN { subject = "Subject%3D%22(?:[A-Za-z0-9-]|%3D|%2C)*%22%3BSerialNumber%3D%22" }
    $1 == "S" && $2 ~ /^[0-9a-f]+$/ && NF == 2 {
      d = dec($2); if (d != "") serials = serials == "" ? d : serials "|" d
      next
    }
    $1 == "B" && NF == 4 && $2 ~ /^[a-z0-9-]+$/ && $3 ~ /^[a-z0-9-]+$/ && $4 ~ /^[1-9][0-9]*$/ {
      b = "Subject%3D%22O%3Dqd%2COU%3D" $2 "%2CCN%3D" $3 "%22%3BSerialNumber%3D%22[0-9]+%22%3BNB%3D%22(?:" below($4) ")%22"
      machines = machines == "" ? b : machines "|" b
    }
    END {
      alts = ""
      if (serials != "") alts = subject "(?:" serials ")%22"
      if (machines != "") alts = alts == "" ? machines : alts "|" machines
      if (alts != "") print "^(?:" alts ")"
    }'
}

# Writes the routes for the lists in folder $1 to file $2 (aside, then
# renamed), the check on loopback port $3.
revoked_write() {
  pattern=$(revoked_pattern "$1") || return 1
  {
    cat <<YML
# Written by revoked.sh from the node agent's lists: do not edit.
http:
  routers:
    revoked-passed:
      entryPoints: [revokedcheck]
      rule: "PathPrefix(\`/\`)"
      priority: 1
      service: ping@internal
      observability:
        accessLogs: false
YML
    if [ -n "$pattern" ]; then
      cat <<YML
    revoked-refused:
      entryPoints: [revokedcheck]
      rule: 'HeaderRegexp(\`X-Forwarded-Tls-Client-Cert-Info\`, \`$pattern\`)'
      priority: 100
      middlewares: [revoked-deny]
      service: ping@internal
YML
    fi
    cat <<YML
  middlewares:
    # The verified client certificate's subject, serial and notBefore; a
    # client's own header is removed.
    cert-start:
      passTLSClientCert:
        info:
          serialNumber: true
          notBefore: true
          subject:
            organization: true
            organizationalUnit: true
            commonName: true
    # Asks revokedcheck with that header alone; its 403 is the answer.
    revoked:
      forwardAuth:
        address: "http://127.0.0.1:$3/"
        authRequestHeaders: ["X-Forwarded-Tls-Client-Cert-Info"]
    # Allows no address: a documentation one (RFC 5737).
    revoked-deny:
      ipAllowList:
        sourceRange: ["192.0.2.1/32"]
YML
  } >"$2.new" || return 1
  mv -f "$2.new" "$2"
}
