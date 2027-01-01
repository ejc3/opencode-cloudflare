# OpenCode behind Cloudflare Access

Open the OpenCode website, sign in through Cloudflare Access, and land directly in Projects. No pairing link,
QR code, server address, or OpenCode password entry.

This small nginx proxy supplies the existing OpenCode server credential after Cloudflare authentication. The
credential stays in an owner-only runtime file and never goes into browser HTML, local storage, URLs, or process
arguments. Native OpenCode authentication remains enabled. HTTP streaming and WebSocket upgrades pass through.

```text
Browser → owner-only Cloudflare Access → cloudflared (validates Access JWT)
        → loopback nginx proxy → authenticated loopback OpenCode server
```

The Cloudflare Access policy and connector's JWT validation are the browser authentication boundary. Both are
required. The proxy rejects foreign `Origin` headers and unexpected `Host` headers and binds only to loopback.

## Agent skill

This repository includes an Agent Skill at [skills/opencode-cloudflare/SKILL.md](skills/opencode-cloudflare/SKILL.md)
so Claude Code, OpenCode, Codex, or Antigravity can set up and verify the full stack for you.

Install the skill with the Agent Skills CLI or copy `skills/opencode-cloudflare/` into your agent's skills directory
(for example `~/.claude/skills/opencode-cloudflare` or `~/.agents/skills/opencode-cloudflare`):

```sh
npx skills add ejc3/opencode-cloudflare
```

## Quick start (scripts)

Prerequisites: Linux with `systemd`, Python 3, `nginx`, `cloudflared`, an existing OpenCode 2 shared service with
working model credentials, and a Cloudflare zone + Access team.

1. Keep native OpenCode on `127.0.0.1:49374`:

   ```sh
   opencode service set hostname 127.0.0.1
   opencode service set port 49374
   opencode service start
   ```

2. Create the exact-host Cloudflare Access application, allow policy, named Tunnel, Access-enforced ingress, and
   proxied DNS CNAME (creates the Access gate **before** publishing the route):

   ```sh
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

   Pass `--dry-run` first to preview every planned resource. Repeat `--email` to admit more than one address.

3. Install the loopback proxy, recovery assets, session seeder, `~/.config/opencode/cloudflare.json`, and systemd unit:

   ```sh
   sudo scripts/install.sh --user "$USER" --hostname "opencode.example.com"
   ```

   Add `--with-seeder` to also install a 5-minute systemd timer (`opencode-seed-session@<user>.timer`) that
   automatically creates OpenCode sessions for directories listed in `~/.config/opencode/seed-dirs.txt` or live
   `tmux` windows in session `main`.

4. Start `cloudflared` using the `0600` token file (or a local `cloudflared.example.yml` config):

   ```sh
   cloudflared tunnel run --token-file /etc/cloudflared/opencode-tunnel.token
   ```

5. Verify every security boundary (native auth, `Host`/`Origin` checks, recovery assets, and public Access redirect):

   ```sh
   scripts/verify.sh --hostname "opencode.example.com"
   ```

## Manual setup

If you prefer not to run the scripts:

1. Copy `cloudflare.example.json` to `~/.config/opencode/cloudflare.json` (`0600`) and set `hostname`.
2. Install the proxy and unit:

   ```sh
   sudo install -d /usr/local/lib/opencode-cloudflare
   sudo install -m 755 proxy.py /usr/local/lib/opencode-cloudflare/proxy.py
   sudo install -m 644 service-worker.js access-refresh.html /usr/local/lib/opencode-cloudflare/
   sudo install -m 644 systemd/opencode-cloudflare@.service /etc/systemd/system/
   sudo systemctl daemon-reload
   sudo systemctl enable --now "opencode-cloudflare@$USER.service"
   ```

3. Route the hostname through a named tunnel to `http://127.0.0.1:49375` with `access.required: true`, `teamName`,
   and `audTag` (see `cloudflared.example.yml`). Publish the route only after the exact-host Access application exists.

## Session seeding

To populate OpenCode's web sidebar with existing project folders without running any model turns:

```sh
opencode-seed-session ~/projects/app-a ~/projects/app-b
opencode-seed-session --from ~/.config/opencode/seed-dirs.txt --from-tmux
```

Seeding is idempotent (directories that already have an active root session are skipped) and talks only to loopback
`127.0.0.1` with proxies and redirects disabled.

## Expired Access session recovery

The web UI uses the network while signed in. Its service worker (`/sw.js`) replaces OpenCode's old offline cache and
removes only that registration's Workbox precache; it keeps projects, browser storage, and other tabs intact. When
Cloudflare sign-in expires, the requesting tab returns through Cloudflare login automatically.

For a tab stuck on an older cached screen, open `/auth/access-refresh` on the public hostname once. This protected
page updates the service worker and checks `/api/info` before returning to `/`.

Restart `opencode-cloudflare@<user>.service` after rotating the native OpenCode server password so the proxy
regenerates its private runtime credential configuration.

## Multi-user hosts

On a shared host with separate Linux accounts (or containers), give each user their own exact hostname
(`opencode-<user>.example.com`), their own Cloudflare Access application admitting only that user (and optionally the
host owner), and their own OpenCode + proxy pair. Do not rely on a wildcard Access application or share a single
OpenCode instance across accounts.

## Verification & tests

```sh
python3 -B -m unittest discover -s tests -v
```

The HTTP integration tests run a real nginx process against a local authenticated test server. They verify that
browser requests need no upstream credentials, incorrect client credentials are replaced, invalid origins and hosts
are rejected before reaching the backend, native authentication remains required, event streams are not buffered, and
the helper scripts and session seeder uphold their boundaries.
