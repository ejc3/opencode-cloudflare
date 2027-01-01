---
name: opencode-cloudflare
description: Set up OpenCode 2 web behind Cloudflare Access and a named Cloudflare Tunnel without pairing links or browser-stored passwords, including loopback nginx proxy, Access JWT validation, optional project session seeding, and end-to-end verification.
---

# OpenCode behind Cloudflare Access

Use this skill when setting up, auditing, or troubleshooting an OpenCode 2 web deployment behind Cloudflare Access on a Linux host.

## Security invariants (never weaken these)

1. **Both listeners stay on loopback (`127.0.0.1`).** Native OpenCode listens on `127.0.0.1:49374`; the credential-injecting nginx proxy listens on `127.0.0.1:49375`. Neither binds `0.0.0.0`.
2. **Cloudflare Access + connector JWT validation are both required.** Create an exact-host self-hosted Access application (never rely on a wildcard Access app that might admit a shared service token) and enable `originRequest.access` (`required: true`, `teamName`, `audTag`) in `cloudflared` **before** publishing the DNS route.
3. **Keep native OpenCode authentication enabled.** The OpenCode server password stays in `~/.config/opencode/service.json` (`0600`) and the proxy's private runtime `nginx.conf` (`0600`). Never copy it into HTML, JavaScript, browser storage, URLs, logs, git, or command-line arguments.
4. **Never pass tokens on `curl` or `cloudflared` argv.** Supply Cloudflare API tokens through stdin/headers or environment variables, and tunnel tokens through `--token-file` (`0600`) or a `0600` credentials file.
5. **Preserve streaming and origin boundaries.** Keep `Host` (`421`) and `Origin` (`403`) checks, strip `Cf-Access-Jwt-Assertion` before forwarding upstream, disable proxy buffering for SSE streams, and preserve WebSocket upgrades.

## Workflow

### 0. Obtain the repository

If your current working directory is not already a checkout of `ejc3/opencode-cloudflare` (containing `proxy.py` and `scripts/install.sh`), clone it first and run the commands below from that directory:

```sh
git clone https://github.com/ejc3/opencode-cloudflare.git ~/opencode-cloudflare
cd ~/opencode-cloudflare
```

### 1. Check prerequisites

Verify the target Linux host has:
- OpenCode 2 installed and configured with working model credentials (`opencode --version` reports `2.x`)
- `python3`, `nginx`, `systemd`, and `cloudflared`
- A Cloudflare zone, Access team name (`<team>.cloudflareaccess.com`), and either a scoped Cloudflare API token (Access: Apps and Policies Edit, Cloudflare Tunnel Edit, Zone DNS Edit) or dashboard access.

Confirm OpenCode's shared service is bound to loopback:

```sh
opencode service set hostname 127.0.0.1
opencode service set port 49374
opencode service start
```

Verify `~/.config/opencode/service.json` exists and has a non-empty `password`.

### 2. Provision Cloudflare Access, Tunnel, and DNS (gate first)

Prefer the API script (`scripts/cloudflare-setup.sh`) over manual dashboard clicks. It creates the exact-host Access application and allow policy **before** publishing the tunnel ingress and CNAME:

```sh
# Read token into env without leaving it in shell history or argv
read -rs CLOUDFLARE_API_TOKEN && export CLOUDFLARE_API_TOKEN
scripts/cloudflare-setup.sh \
  --account-id "<CLOUDFLARE_ACCOUNT_ID>" \
  --zone-id "<CLOUDFLARE_ZONE_ID>" \
  --team-name "<ACCESS_TEAM_NAME>" \
  --hostname "opencode.example.com" \
  --email "you@example.com" \
  --token-file "/etc/cloudflared/opencode-tunnel.token"
unset CLOUDFLARE_API_TOKEN
```

- Pass `--dry-run` first to inspect every planned resource.
- For multi-user hosts (one Linux account per person), give each account its own exact hostname (`opencode-<user>.example.com`), its own Access application allowing only that user (and optionally the host owner), and its own loopback/container proxy. Never share one OpenCode instance or wildcard Access policy across users.
- If configuring `cloudflared` manually instead, start from `cloudflared.example.yml` and set `access.required: true`, `teamName`, and `audTag` before creating the DNS CNAME.

### 3. Install the proxy and systemd unit

Run the idempotent host installer:

```sh
sudo scripts/install.sh \
  --user "$USER" \
  --hostname "opencode.example.com" \
  --port 49374 \
  --proxy-port 49375
```

Add `--with-seeder` if you also want a 5-minute systemd timer that automatically ensures active project directories (listed in `~/.config/opencode/seed-dirs.txt` or live `tmux` windows) appear as sessions in the OpenCode web UI.

Start `cloudflared` with the tunnel token file (for example `cloudflared tunnel run --token-file /etc/cloudflared/opencode-tunnel.token` under systemd, owned by `cloudflared`/`root` mode `0600`).

### 4. Optional: seed project sessions

Create root OpenCode sessions for existing project directories (zero model turns, idempotent, loopback-only):

```sh
# Explicit directories
opencode-seed-session ~/projects/app-a ~/projects/app-b

# From a newline-separated list and/or live tmux windows in session "main"
opencode-seed-session --from ~/.config/opencode/seed-dirs.txt --from-tmux
```

### 5. Verify every security boundary

Run the verification script before handing off the URL:

```sh
scripts/verify.sh \
  --hostname "opencode.example.com" \
  --port 49374 \
  --proxy-port 49375
```

It checks:
1. Native OpenCode (`127.0.0.1:49374`) rejects unauthenticated requests (`401`).
2. Loopback proxy (`127.0.0.1:49375`) rejects unexpected `Host` (`421`) and foreign `Origin` (`403`).
3. Recovery assets (`/sw.js`, `/auth/access-refresh`) return `200`, `Cache-Control: no-store`, and `X-Content-Type-Options: nosniff`, and reject `POST` (`405`).
4. Public `https://<hostname>/api/info` redirects anonymous browsers to Cloudflare Access (`302` to `*.cloudflareaccess.com`) and never returns `200`.

## Troubleshooting

- **Browser stuck on an old cached loading screen:** Open `https://<hostname>/auth/access-refresh` once. It registers the updated `/sw.js`, clears the stale Workbox precache, checks `/api/info`, and returns to `/`.
- **Rotated OpenCode server password:** Restart `opencode-cloudflare@<user>.service` so `proxy.py` regenerates its private runtime `nginx.conf` from `~/.config/opencode/service.json`.
- **502 Bad Gateway after login:** Check `systemctl status opencode-cloudflare@<user>.service` and confirm native OpenCode is listening on `127.0.0.1:49374` (`ss -tlnp | grep 4937`).
- **403 from `cloudflared`:** Confirm `audTag` in the tunnel ingress matches the exact Access application AUD for `<hostname>` and that the signed-in email is allowed by that app's policy.
