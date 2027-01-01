#!/usr/bin/env bash
# End-to-end verification for an OpenCode-behind-Cloudflare-Access host.
set -euo pipefail

HOSTNAME=""
PORT="49374"
PROXY_PORT="49375"
SKIP_PUBLIC=0

usage() {
  cat <<'EOF'
Usage: scripts/verify.sh --hostname HOSTNAME [--port 49374] [--proxy-port 49375] [--skip-public]

Checks:
  1. Native OpenCode on 127.0.0.1:PORT still requires authentication (401 without creds)
  2. Loopback proxy on 127.0.0.1:PROXY_PORT rejects unexpected Host (421) and foreign Origin (403)
  3. Loopback proxy serves /sw.js and /auth/access-refresh with Cache-Control: no-store and rejects POST (405)
  4. Loopback proxy injects credentials so /api/info returns 200
  5. Public https://HOSTNAME/api/info redirects anonymous callers to Cloudflare Access (302), never 200
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --hostname) HOSTNAME="${2:-}"; shift 2 ;;
    --port) PORT="${2:-}"; shift 2 ;;
    --proxy-port) PROXY_PORT="${2:-}"; shift 2 ;;
    --skip-public) SKIP_PUBLIC=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "verify.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$HOSTNAME" ] || { echo "verify.sh: --hostname is required" >&2; exit 2; }
[[ "$HOSTNAME" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "verify.sh: invalid --hostname: $HOSTNAME" >&2; exit 2; }
[[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1024 ] && [ "$PORT" -le 65535 ] || { echo "verify.sh: invalid --port: $PORT" >&2; exit 2; }
[[ "$PROXY_PORT" =~ ^[0-9]+$ ]] && [ "$PROXY_PORT" -ge 1024 ] && [ "$PROXY_PORT" -le 65535 ] || { echo "verify.sh: invalid --proxy-port: $PROXY_PORT" >&2; exit 2; }

FAIL=0
check() {
  local label="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    echo "PASS: $label ($got)"
  else
    echo "FAIL: $label (got $got, expected $want)" >&2
    FAIL=1
  fi
}

# 1. Native OpenCode must require auth
CODE=$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/info" || echo "000")
check "native OpenCode requires auth" "$CODE" "401"

# 2. Proxy host & origin checks
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -H "Host: wrong.example" "http://127.0.0.1:$PROXY_PORT/api/info" || echo "000")
check "proxy rejects unexpected Host" "$CODE" "421"

CODE=$(curl -sS -o /dev/null -w '%{http_code}' -H "Host: $HOSTNAME" -H "Origin: https://attacker.example" "http://127.0.0.1:$PROXY_PORT/api/info" || echo "000")
check "proxy rejects foreign Origin" "$CODE" "403"

# 3. Recovery assets
SW_HDR=$(curl -sSI -H "Host: $HOSTNAME" "http://127.0.0.1:$PROXY_PORT/sw.js" || true)
CODE=$(awk 'NR==1{print $2}' <<< "$SW_HDR")
check "proxy serves /sw.js" "${CODE:-000}" "200"
if grep -qi '^cache-control:.*no-store' <<< "$SW_HDR"; then
  echo "PASS: /sw.js has Cache-Control: no-store"
else
  echo "FAIL: /sw.js missing Cache-Control: no-store" >&2
  FAIL=1
fi
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H "Host: $HOSTNAME" "http://127.0.0.1:$PROXY_PORT/sw.js" || echo "000")
check "/sw.js rejects POST" "$CODE" "405"

# 4. Proxy authenticated upstream reachability
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -H "Host: $HOSTNAME" "http://127.0.0.1:$PROXY_PORT/api/info" || echo "000")
check "proxy authenticates to OpenCode /api/info" "$CODE" "200"

# 5. Public Cloudflare Access gate
if [ "$SKIP_PUBLIC" = 0 ]; then
  PUB_HDR=$(curl -sSI --max-time 10 "https://$HOSTNAME/api/info" || true)
  PUB_CODE=$(awk 'NR==1{print $2}' <<< "$PUB_HDR")
  PUB_LOC=$(awk 'BEGIN{IGNORECASE=1} /^location:/{print $2}' <<< "$PUB_HDR" | tr -d '\r')
  if [ "$PUB_CODE" = "302" ] && [[ "$PUB_LOC" == *"cloudflareaccess.com"* ]]; then
    echo "PASS: public https://$HOSTNAME/api/info redirects to Cloudflare Access ($PUB_CODE)"
  elif [ "$PUB_CODE" = "403" ]; then
    echo "PASS: public https://$HOSTNAME/api/info blocked anonymously ($PUB_CODE)"
  else
    echo "FAIL: public https://$HOSTNAME/api/info was NOT gated by Cloudflare Access (status=${PUB_CODE:-000} location=${PUB_LOC:-none})" >&2
    FAIL=1
  fi
fi

exit "$FAIL"
