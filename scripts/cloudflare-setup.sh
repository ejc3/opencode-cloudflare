#!/usr/bin/env bash
# Provision an exact-host Cloudflare Access application, named Cloudflare Tunnel,
# Access-enforced tunnel ingress, and proxied CNAME DNS record for OpenCode.
#
# Creates the Access gate BEFORE publishing the tunnel ingress and DNS record.
# Never passes CLOUDFLARE_API_TOKEN on curl's command line (uses -H @- on stdin).
set -euo pipefail
{ set +x; } 2>/dev/null

ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-}"
ZONE_ID="${CLOUDFLARE_ZONE_ID:-}"
TEAM_NAME="${CLOUDFLARE_ACCESS_TEAM:-}"
HOSTNAME=""
PROXY_PORT="49375"
TUNNEL_NAME=""
TOKEN_FILE=""
SESSION_DURATION="24h"
DRY_RUN=0
TOKEN_STDIN=0
EMAILS=()

usage() {
  cat <<'EOF'
Usage: scripts/cloudflare-setup.sh --account-id ID --zone-id ID --team-name TEAM \
         --hostname HOSTNAME --email EMAIL [--email EMAIL ...] [options]

Environment:
  CLOUDFLARE_API_TOKEN   Scoped token with:
                           - Account / Access: Apps and Policies (Edit)
                           - Account / Cloudflare Tunnel (Edit)
                           - Zone / DNS (Edit)
                         (or pass --token-stdin to read the token from stdin)

Options:
  --account-id ID        Cloudflare account ID (or CLOUDFLARE_ACCOUNT_ID)
  --zone-id ID           Cloudflare zone ID for the hostname's domain (or CLOUDFLARE_ZONE_ID)
  --team-name TEAM       Cloudflare Access team name (the <team> in <team>.cloudflareaccess.com)
  --hostname HOSTNAME    Exact public hostname (e.g. opencode.example.com)
  --email EMAIL          Allowed email address (repeatable for multi-email policies)
  --proxy-port PORT      Loopback proxy port on the host (default: 49375)
  --tunnel-name NAME     Named tunnel to create or reuse (default: opencode-<hostname-slug>)
  --token-file PATH      Write the tunnel connector token to PATH (mode 0600; never printed)
  --session-duration DUR Cloudflare Access session duration (default: 24h)
  --token-stdin          Read CLOUDFLARE_API_TOKEN from stdin
  --dry-run              Validate inputs and print planned Cloudflare API calls without mutating
  -h, --help             Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --account-id) ACCOUNT_ID="${2:-}"; shift 2 ;;
    --zone-id) ZONE_ID="${2:-}"; shift 2 ;;
    --team-name) TEAM_NAME="${2:-}"; shift 2 ;;
    --hostname) HOSTNAME="${2:-}"; shift 2 ;;
    --email) EMAILS+=("${2:-}"); shift 2 ;;
    --proxy-port) PROXY_PORT="${2:-}"; shift 2 ;;
    --tunnel-name) TUNNEL_NAME="${2:-}"; shift 2 ;;
    --token-file) TOKEN_FILE="${2:-}"; shift 2 ;;
    --session-duration) SESSION_DURATION="${2:-}"; shift 2 ;;
    --token-stdin) TOKEN_STDIN=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "cloudflare-setup.sh: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[ -n "$ACCOUNT_ID" ] || { echo "cloudflare-setup.sh: --account-id is required" >&2; exit 2; }
[[ "$ACCOUNT_ID" =~ ^[a-f0-9]{32}$ ]] || { echo "cloudflare-setup.sh: invalid --account-id (expected 32 hex chars)" >&2; exit 2; }
[ -n "$ZONE_ID" ] || { echo "cloudflare-setup.sh: --zone-id is required" >&2; exit 2; }
[[ "$ZONE_ID" =~ ^[a-f0-9]{32}$ ]] || { echo "cloudflare-setup.sh: invalid --zone-id (expected 32 hex chars)" >&2; exit 2; }
[ -n "$TEAM_NAME" ] || { echo "cloudflare-setup.sh: --team-name is required" >&2; exit 2; }
[[ "$TEAM_NAME" =~ ^[a-z0-9-]+$ ]] || { echo "cloudflare-setup.sh: invalid --team-name: $TEAM_NAME" >&2; exit 2; }
[ -n "$HOSTNAME" ] || { echo "cloudflare-setup.sh: --hostname is required" >&2; exit 2; }
[[ "$HOSTNAME" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "cloudflare-setup.sh: invalid --hostname: $HOSTNAME" >&2; exit 2; }
[ "${#EMAILS[@]}" -gt 0 ] || { echo "cloudflare-setup.sh: at least one --email is required" >&2; exit 2; }
for e in "${EMAILS[@]}"; do
  [[ "$e" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { echo "cloudflare-setup.sh: invalid --email" >&2; exit 2; }
done
[[ "$PROXY_PORT" =~ ^[0-9]+$ ]] && [ "$PROXY_PORT" -ge 1024 ] && [ "$PROXY_PORT" -le 65535 ] || { echo "cloudflare-setup.sh: invalid --proxy-port: $PROXY_PORT" >&2; exit 2; }
[[ "$SESSION_DURATION" =~ ^[0-9]+[smhd]$ ]] || { echo "cloudflare-setup.sh: invalid --session-duration: $SESSION_DURATION" >&2; exit 2; }

if [ -z "$TUNNEL_NAME" ]; then
  SLUG=$(printf '%s' "$HOSTNAME" | tr '.' '-')
  TUNNEL_NAME="opencode-$SLUG"
fi
[[ "$TUNNEL_NAME" =~ ^[a-zA-Z0-9._-]+$ ]] || { echo "cloudflare-setup.sh: invalid --tunnel-name: $TUNNEL_NAME" >&2; exit 2; }

if [ "$DRY_RUN" = 1 ]; then
  cat <<EOF
[dry-run] Planned Cloudflare setup for https://$HOSTNAME:
  1. Access app (self_hosted, exact domain $HOSTNAME, session $SESSION_DURATION) in account $ACCOUNT_ID
     Policy: allow ${#EMAILS[@]} email address(es)
  2. Named Cloudflare Tunnel: $TUNNEL_NAME (config_src=cloudflare)
  3. Tunnel ingress (published only after Access app exists):
       $HOSTNAME -> http://127.0.0.1:$PROXY_PORT
       originRequest.access: required=true, teamName=$TEAM_NAME, audTag=[<app-aud>]
       catch-all -> http_status:404
  4. Proxied DNS CNAME in zone $ZONE_ID:
       $HOSTNAME -> <tunnel-id>.cfargotunnel.com
EOF
  [ -n "$TOKEN_FILE" ] && echo "  5. Write tunnel connector token to $TOKEN_FILE (mode 0600)"
  exit 0
fi

if [ "$TOKEN_STDIN" = 1 ]; then
  IFS= read -r CLOUDFLARE_API_TOKEN
fi
[ -n "${CLOUDFLARE_API_TOKEN:-}" ] || { echo "cloudflare-setup.sh: CLOUDFLARE_API_TOKEN is required (env or --token-stdin)" >&2; exit 2; }
command -v curl >/dev/null 2>&1 || { echo "cloudflare-setup.sh: curl is required" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "cloudflare-setup.sh: python3 is required" >&2; exit 1; }

API="https://api.cloudflare.com/client/v4"

cf_api() {
  local method="$1" path="$2" body="${3:-}"
  local resp body_file=""
  if [ -n "$body" ]; then
    body_file=$(umask 077 && mktemp)
    printf '%s' "$body" > "$body_file"
    resp=$(printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN" | \
      curl -fsS -X "$method" -H @- -H 'Content-Type: application/json' --data-binary "@$body_file" "$API$path") || {
      rm -f "$body_file"
      return 1
    }
    rm -f "$body_file"
  else
    resp=$(printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN" | \
      curl -fsS -X "$method" -H @- "$API$path")
  fi
  python3 -c '
import json, sys
d = json.load(sys.stdin)
if not d.get("success"):
    sys.stderr.write("Cloudflare API error: " + json.dumps(d.get("errors", d)) + "\n")
    sys.exit(1)
print(json.dumps(d))
' <<< "$resp"
}

echo "1/4 Creating or reusing exact-host Cloudflare Access application for $HOSTNAME..."
APPS_JSON=$(cf_api GET "/accounts/$ACCOUNT_ID/access/apps?per_page=100")
APP_INFO=$(python3 -c '
import json, sys
host = sys.argv[1]
for app in json.load(sys.stdin).get("result") or []:
    if app.get("domain") == host and app.get("type") == "self_hosted":
        print(app["id"], app["aud"])
        break
' "$HOSTNAME" <<< "$APPS_JSON")

if [ -n "$APP_INFO" ]; then
  APP_ID=$(awk '{print $1}' <<< "$APP_INFO")
  APP_AUD=$(awk '{print $2}' <<< "$APP_INFO")
  echo "    Reusing existing Access app id=$APP_ID aud=$APP_AUD"
else
  APP_BODY=$(python3 -c '
import json, sys
print(json.dumps({
    "name": f"OpenCode ({sys.argv[1]})",
    "domain": sys.argv[1],
    "type": "self_hosted",
    "session_duration": sys.argv[2],
    "app_launcher_visible": False,
}))
' "$HOSTNAME" "$SESSION_DURATION")
  CREATED_APP=$(cf_api POST "/accounts/$ACCOUNT_ID/access/apps" "$APP_BODY")
  APP_ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["id"])' <<< "$CREATED_APP")
  APP_AUD=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["aud"])' <<< "$CREATED_APP")
  echo "    Created Access app id=$APP_ID aud=$APP_AUD"
fi

POLICIES_JSON=$(cf_api GET "/accounts/$ACCOUNT_ID/access/apps/$APP_ID/policies")
POLICY_CHECK=$(python3 -c '
import json, sys
policies = json.load(sys.stdin).get("result") or []
managed_id = ""
unexpected = []
for pol in policies:
    if pol.get("name") == "OpenCode allowed emails" and not managed_id:
        managed_id = pol.get("id") or ""
    else:
        unexpected.append("%s (decision=%s, id=%s)" % (pol.get("name", "<unnamed>"), pol.get("decision", "?"), pol.get("id", "?")))
if unexpected:
    sys.stderr.write(
        "cloudflare-setup.sh: refusing to reuse Access app with unmanaged policies (could widen access beyond --email): "
        + "; ".join(unexpected)
        + "\nRemove or reconcile those policies in Cloudflare Access first.\n"
    )
    sys.exit(1)
print(managed_id)
' <<< "$POLICIES_JSON")
POLICY_ID="$POLICY_CHECK"

POLICY_BODY=$(python3 -c '
import json, sys
dur = sys.argv[1]
emails = sys.argv[2:]
print(json.dumps({
    "name": "OpenCode allowed emails",
    "decision": "allow",
    "precedence": 1,
    "session_duration": dur,
    "include": [{"email": {"email": e}} for e in emails],
}))
' "$SESSION_DURATION" "${EMAILS[@]}")

if [ -n "$POLICY_ID" ]; then
  cf_api PUT "/accounts/$ACCOUNT_ID/access/apps/$APP_ID/policies/$POLICY_ID" "$POLICY_BODY" >/dev/null
  echo "    Updated allow policy id=$POLICY_ID (${#EMAILS[@]} email(s))"
else
  cf_api POST "/accounts/$ACCOUNT_ID/access/apps/$APP_ID/policies" "$POLICY_BODY" >/dev/null
  echo "    Created allow policy (${#EMAILS[@]} email(s))"
fi

echo "2/4 Creating or reusing named Cloudflare Tunnel $TUNNEL_NAME..."
TUNNELS_JSON=$(cf_api GET "/accounts/$ACCOUNT_ID/cfd_tunnel?is_deleted=false&name=$TUNNEL_NAME")
TUNNEL_ID=$(python3 -c '
import json, sys
name = sys.argv[1]
for t in json.load(sys.stdin).get("result") or []:
    if t.get("name") == name and not t.get("deleted_at"):
        print(t["id"])
        break
' "$TUNNEL_NAME" <<< "$TUNNELS_JSON")

if [ -n "$TUNNEL_ID" ]; then
  echo "    Reusing existing tunnel id=$TUNNEL_ID"
else
  TUNNEL_BODY=$(python3 -c '
import base64, json, os, sys
print(json.dumps({
    "name": sys.argv[1],
    "tunnel_secret": base64.b64encode(os.urandom(32)).decode("ascii"),
    "config_src": "cloudflare",
}))
' "$TUNNEL_NAME")
  CREATED_TUNNEL=$(cf_api POST "/accounts/$ACCOUNT_ID/cfd_tunnel" "$TUNNEL_BODY")
  TUNNEL_ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["id"])' <<< "$CREATED_TUNNEL")
  echo "    Created tunnel id=$TUNNEL_ID"
fi

echo "3/4 Publishing tunnel ingress with mandatory Access JWT validation..."
INGRESS_BODY=$(python3 -c '
import json, sys
host, port, team, aud = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
print(json.dumps({
    "config": {
        "ingress": [
            {
                "hostname": host,
                "service": f"http://127.0.0.1:{port}",
                "originRequest": {
                    "access": {
                        "required": True,
                        "teamName": team,
                        "audTag": [aud],
                    }
                },
            },
            {"service": "http_status:404"},
        ]
    }
}))
' "$HOSTNAME" "$PROXY_PORT" "$TEAM_NAME" "$APP_AUD")
cf_api PUT "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/configurations" "$INGRESS_BODY" >/dev/null
echo "    Ingress active: $HOSTNAME -> http://127.0.0.1:$PROXY_PORT (Access required)"

echo "4/4 Creating or updating proxied DNS CNAME for $HOSTNAME..."
DNS_TARGET="$TUNNEL_ID.cfargotunnel.com"
DNS_LIST=$(cf_api GET "/zones/$ZONE_ID/dns_records?type=CNAME&name=$HOSTNAME")
DNS_ID=$(python3 -c '
import json, sys
recs = json.load(sys.stdin).get("result") or []
if recs:
    print(recs[0]["id"])
' <<< "$DNS_LIST")
DNS_BODY=$(python3 -c '
import json, sys
print(json.dumps({
    "type": "CNAME",
    "name": sys.argv[1],
    "content": sys.argv[2],
    "ttl": 1,
    "proxied": True,
}))
' "$HOSTNAME" "$DNS_TARGET")

if [ -n "$DNS_ID" ]; then
  cf_api PUT "/zones/$ZONE_ID/dns_records/$DNS_ID" "$DNS_BODY" >/dev/null
  echo "    Updated CNAME $HOSTNAME -> $DNS_TARGET (proxied)"
else
  cf_api POST "/zones/$ZONE_ID/dns_records" "$DNS_BODY" >/dev/null
  echo "    Created CNAME $HOSTNAME -> $DNS_TARGET (proxied)"
fi

if [ -n "$TOKEN_FILE" ]; then
  TOK_JSON=$(cf_api GET "/accounts/$ACCOUNT_ID/cfd_tunnel/$TUNNEL_ID/token")
  install -d -m 700 "$(dirname "$TOKEN_FILE")"
  TMP_TOK=$(mktemp "${TOKEN_FILE}.XXXXXX")
  trap 'rm -f "$TMP_TOK"' EXIT
  chmod 600 "$TMP_TOK"
  python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)["result"])' <<< "$TOK_JSON" > "$TMP_TOK"
  mv -f "$TMP_TOK" "$TOKEN_FILE"
  trap - EXIT
  echo "Wrote tunnel connector token to $TOKEN_FILE (mode 0600)."
fi

unset CLOUDFLARE_API_TOKEN
cat <<EOF

Done.
  Hostname:    https://$HOSTNAME
  Access App:  $APP_ID
  Access AUD:  $APP_AUD
  Tunnel ID:   $TUNNEL_ID
  DNS CNAME:   $HOSTNAME -> $DNS_TARGET

Next:
  1. Run: sudo scripts/install.sh --user "\$USER" --hostname "$HOSTNAME" --proxy-port "$PROXY_PORT"
  2. Run cloudflared with the tunnel token file (never pass the token on argv):
       cloudflared tunnel run --token-file "${TOKEN_FILE:-/etc/cloudflared/opencode-tunnel.token}"
  3. Verify: scripts/verify.sh --hostname "$HOSTNAME" --proxy-port "$PROXY_PORT"
EOF
