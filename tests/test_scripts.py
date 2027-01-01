import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
import urllib.error
import urllib.parse


REPO = Path(__file__).resolve().parents[1]
SCRIPTS = REPO / "scripts"
SEED_SPEC = importlib.util.spec_from_file_location("seed_session", SCRIPTS / "seed-session.py")
seed = importlib.util.module_from_spec(SEED_SPEC)
SEED_SPEC.loader.exec_module(seed)


class MockOpenCodeHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _authorized(self):
        return self.headers.get("Authorization") == self.server.expected_auth

    def _send_json(self, code, payload):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1/other")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if not self._authorized():
            self._send_json(401, {"error": "unauthorized"})
            return
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path == "/api/info":
            self._send_json(200, {"version": "2.7.0"})
            return
        if parsed.path == "/api/session":
            qs = urllib.parse.parse_qs(parsed.query)
            directory = (qs.get("directory") or [""])[0]
            matches = [s for s in self.server.sessions if s["directory"] == directory]
            self._send_json(200, {"data": matches})
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self):
        if not self._authorized():
            self._send_json(401, {"error": "unauthorized"})
            return
        if self.path == "/api/session":
            length = int(self.headers.get("Content-Length") or 0)
            payload = json.loads(self.rfile.read(length).decode("utf-8"))
            directory = payload["location"]["directory"]
            item = {
                "id": f"sess-{len(self.server.sessions) + 1}",
                "directory": directory,
                "title": payload["title"],
            }
            self.server.sessions.append(item)
            self._send_json(200, {"data": item})
            return
        self._send_json(404, {"error": "not found"})


class SeedSessionTests(unittest.TestCase):
    def setUp(self):
        self.password = "seed-test-secret"
        self.auth = "Basic " + base64.b64encode(("opencode:" + self.password).encode()).decode()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), MockOpenCodeHandler)
        self.server.expected_auth = self.auth
        self.server.sessions = []
        self.addCleanup(self.server.server_close)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.shutdown)

    def test_seed_is_idempotent_and_refuses_redirects(self):
        client = seed.Client(f"http://127.0.0.1:{self.server.server_port}", self.password)
        self.assertEqual(client.wait_ready()["version"], "2.7.0")
        with tempfile.TemporaryDirectory() as tmp:
            app_dir = Path(tmp) / "my-app"
            wt_dir = Path(tmp) / "feature-wt" / "w"
            app_dir.mkdir(parents=True)
            wt_dir.mkdir(parents=True)
            dirs = seed.collect_dirs([str(app_dir), str(wt_dir), str(app_dir)], [], False, tmp, {})
            self.assertEqual(len(dirs), 2)

            created, failed = seed.seed_dirs(client, dirs)
            self.assertEqual((created, failed), (2, 0))
            titles = {s["directory"]: s["title"] for s in self.server.sessions}
            self.assertEqual(titles[os.path.realpath(app_dir)], "my-app")
            self.assertEqual(titles[os.path.realpath(wt_dir)], "feature-wt/w")

            # Second run must not create duplicates.
            created2, failed2 = seed.seed_dirs(client, dirs)
            self.assertEqual((created2, failed2), (0, 0))
            self.assertEqual(len(self.server.sessions), 2)

        with self.assertRaises(urllib.error.HTTPError):
            client.request("GET", "/redirect")

    def test_load_service_validates_port_and_password(self):
        with tempfile.TemporaryDirectory() as tmp:
            cfg = Path(tmp) / ".config/opencode"
            cfg.mkdir(parents=True)
            (cfg / "service.json").write_text(json.dumps({"password": "ok", "port": 80}))
            with self.assertRaises(RuntimeError):
                seed.load_service(tmp)
            (cfg / "service.json").write_text(json.dumps({"password": "", "port": 49374}))
            with self.assertRaises(RuntimeError):
                seed.load_service(tmp)
            (cfg / "service.json").write_text(json.dumps({"password": "ok", "port": 49374}))
            self.assertEqual(seed.load_service(tmp), ("http://127.0.0.1:49374", "ok"))


class ShellScriptsAndSkillTests(unittest.TestCase):
    def test_shell_scripts_pass_bash_syntax_check(self):
        for name in ("install.sh", "cloudflare-setup.sh", "verify.sh"):
            with self.subTest(script=name):
                r = subprocess.run(["bash", "-n", str(SCRIPTS / name)], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr)

    def test_install_dry_run_and_validation(self):
        r = subprocess.run(
            ["bash", str(SCRIPTS / "install.sh"), "--dry-run", "--user", "alice",
             "--hostname", "opencode.example.com", "--with-seeder"],
            capture_output=True, text=True,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("opencode.example.com", r.stdout)
        self.assertIn("opencode-seed-session@.timer", r.stdout)

        bad = subprocess.run(
            ["bash", str(SCRIPTS / "install.sh"), "--dry-run", "--user", "alice",
             "--hostname", "bad host;rm -rf /"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(bad.returncode, 0)

        same_port = subprocess.run(
            ["bash", str(SCRIPTS / "install.sh"), "--dry-run", "--user", "alice",
             "--hostname", "opencode.example.com", "--port", "49374", "--proxy-port", "49374"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(same_port.returncode, 0)

    def test_cloudflare_setup_dry_run_and_validation(self):
        r = subprocess.run(
            ["bash", str(SCRIPTS / "cloudflare-setup.sh"), "--dry-run",
             "--account-id", "0123456789abcdef0123456789abcdef",
             "--zone-id", "fedcba9876543210fedcba9876543210",
             "--team-name", "example-team",
             "--hostname", "opencode.example.com",
             "--email", "owner@example.com",
             "--email", "member@example.com",
             "--token-file", "/etc/cloudflared/opencode.token"],
            capture_output=True, text=True,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("allow 2 email address(es)", r.stdout)
        self.assertIn("required=true", r.stdout)
        self.assertIn("opencode.example.com -> http://127.0.0.1:49375", r.stdout)

        bad_acct = subprocess.run(
            ["bash", str(SCRIPTS / "cloudflare-setup.sh"), "--dry-run",
             "--account-id", "not-hex",
             "--zone-id", "fedcba9876543210fedcba9876543210",
             "--team-name", "example-team",
             "--hostname", "opencode.example.com",
             "--email", "owner@example.com"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(bad_acct.returncode, 0)

    def test_cloudflare_setup_rejects_unmanaged_existing_policies(self):
        script_text = (SCRIPTS / "cloudflare-setup.sh").read_text(encoding="utf-8")
        self.assertIn("refusing to reuse Access app with unmanaged policies", script_text)
        self.assertIn('--data-binary "@$body_file"', script_text)
        self.assertNotIn('--data-binary "$body"', script_text)

    def test_verify_validation(self):
        bad = subprocess.run(
            ["bash", str(SCRIPTS / "verify.sh"), "--hostname", "bad host"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(bad.returncode, 0)

    def test_skill_has_valid_frontmatter(self):
        skill = (REPO / "skills/opencode-cloudflare/SKILL.md").read_text(encoding="utf-8")
        self.assertTrue(skill.startswith("---\n"))
        self.assertIn("name: opencode-cloudflare\n", skill)
        self.assertIn("description:", skill)
        self.assertIn("git clone https://github.com/ejc3/opencode-cloudflare.git", skill)
        self.assertIn("scripts/cloudflare-setup.sh", skill)
        self.assertIn("scripts/install.sh", skill)
        self.assertIn("scripts/verify.sh", skill)


if __name__ == "__main__":
    unittest.main()
