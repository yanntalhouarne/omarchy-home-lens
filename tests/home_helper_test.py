#!/usr/bin/env python3
import http.server
import importlib.util
import json
import os
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

HELPER_PATH = Path(__file__).resolve().parent.parent / "helpers" / "home_helper.py"
spec = importlib.util.spec_from_file_location("home_helper", HELPER_PATH)
assert spec and spec.loader
HH = importlib.util.module_from_spec(spec)
spec.loader.exec_module(HH)


class _TestServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class HomeHelperTest(unittest.TestCase):
    def test_url_validation_and_private_http_guard(self) -> None:
        self.assertEqual(HH.parse_ha_url("https://home.example.com"), ("https", "home.example.com", 443, ""))
        self.assertEqual(HH.parse_ha_url("http://192.168.1.50:8123"), ("http", "192.168.1.50", 8123, ""))
        self.assertEqual(HH.parse_ha_url("http://100.88.1.4:8123"), ("http", "100.88.1.4", 8123, ""))
        self.assertEqual(HH.parse_ha_url("http://homeassistant.local:8123"), ("http", "homeassistant.local", 8123, ""))

        # Public plaintext HTTP must be refused
        _, _, _, err = HH.parse_ha_url("http://ha.public-domain.org:8123")
        self.assertTrue(bool(err))
        # Path/query/credentials in base URL must be refused
        _, _, _, err2 = HH.parse_ha_url("https://user:pass@home.local/api")
        self.assertTrue(bool(err2))
        # Non-HTTP(S) schemes must be refused
        _, _, _, err3 = HH.parse_ha_url("file:///etc/passwd")
        self.assertTrue(bool(err3))

    def test_parse_ha_states_classifies_entities(self) -> None:
        raw = [
            {
                "entity_id": "light.desk",
                "state": "on",
                "attributes": {"friendly_name": "Desk Lamp", "brightness": 128, "supported_color_modes": ["brightness"]},
            },
            {
                "entity_id": "lock.front_door",
                "state": "locked",
                "attributes": {"friendly_name": "Front Door"},
            },
            {
                "entity_id": "climate.living",
                "state": "heat",
                "attributes": {"friendly_name": "Living HVAC", "current_temperature": 21.5, "temperature": 22.0, "hvac_modes": ["heat", "off"]},
            },
            {
                "entity_id": "sensor.office_temp",
                "state": "22.3",
                "attributes": {"friendly_name": "Office Temp", "device_class": "temperature", "unit_of_measurement": "°C"},
            },
            {
                "entity_id": "scene.movie_night",
                "state": "scening",
                "attributes": {"friendly_name": "Movie Night"},
            },
            {
                "entity_id": "sensor.ignored_diag",
                "state": "10",
                "attributes": {"friendly_name": "Diag", "device_class": "temperature", "entity_category": "diagnostic"},
            },
            {
                "entity_id": "light.offline",
                "state": "unavailable",
                "attributes": {"friendly_name": "Offline Lamp"},
            },
        ]
        parsed = HH.parse_ha_states(raw)
        self.assertEqual(len(parsed["devices"]), 2)
        self.assertEqual(parsed["devices"][0]["entityId"], "light.desk")
        self.assertEqual(parsed["devices"][0]["brightnessPct"], 50)
        self.assertTrue(parsed["devices"][1]["guarded"])
        self.assertEqual(len(parsed["thermostats"]), 1)
        self.assertEqual(len(parsed["sensors"]), 1)
        self.assertEqual(len(parsed["scenes"]), 1)
        self.assertEqual(parsed["summary"]["lightsOn"], 1)
        self.assertEqual(parsed["summary"]["lightsTotal"], 1)

    def test_service_allowlist_and_bulk_all_restriction(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cpath = os.path.join(td, "credentials.json")
            # Disallowed domain (shell_command) rejected before network
            r1 = HH.cmd_call_service(json.dumps({"domain": "shell_command", "service": "run", "entityId": "shell_command.x"}), creds_path=cpath)
            self.assertFalse(r1["ok"])
            self.assertIn("not permitted", r1["error"])

            # Domain mismatch rejected
            r2 = HH.cmd_call_service(json.dumps({"domain": "light", "service": "toggle", "entityId": "lock.front_door"}), creds_path=cpath)
            self.assertFalse(r2["ok"])
            self.assertIn("mismatch", r2["error"])

            # Bulk 'all' refused on locks
            r3 = HH.cmd_call_service(json.dumps({"domain": "lock", "service": "unlock", "entityId": "all"}), creds_path=cpath)
            self.assertFalse(r3["ok"])
            self.assertIn("light.turn_off", r3["error"])

    def test_private_creds_storage_fifo_safety_and_legacy_lockdown(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cpath = os.path.join(td, "credentials.json")
            HH._write_creds({
                "baseUrl": "http://127.0.0.1:8123",
                "token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.testtoken123456",
                "pinnedFingerprint": "",
            }, creds_path=cpath)
            self.assertEqual(stat.S_IMODE(os.stat(cpath).st_mode), 0o600)
            loaded = HH._read_creds(creds_path=cpath)
            assert loaded is not None
            self.assertEqual(loaded["host"], "127.0.0.1")

            # Legacy insecure permissions: reader must tighten to 0600 immediately AND refuse reuse
            os.chmod(cpath, 0o644)
            self.assertIsNone(HH._read_creds(creds_path=cpath))
            self.assertEqual(stat.S_IMODE(os.stat(cpath).st_mode), 0o600)

            # Symlinks refused
            link = os.path.join(td, "link.json")
            os.symlink(cpath, link)
            self.assertIsNone(HH._read_creds(creds_path=link))

            # FIFO must never block the helper (O_NONBLOCK)
            fifo = os.path.join(td, "creds.fifo")
            os.mkfifo(fifo, 0o600)
            t0 = time.monotonic()
            self.assertIsNone(HH._read_creds(creds_path=fifo))
            self.assertLess(time.monotonic() - t0, 1.0)

    def test_no_redirect_and_wall_clock_deadline_against_local_server(self) -> None:
        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                if self.path == "/api/redirect":
                    self.send_response(302)
                    self.send_header("Location", "https://attacker.example/steal")
                    self.end_headers()
                elif self.path == "/api/trickle":
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    for _ in range(15):
                        try:
                            self.wfile.write(b" ")
                            self.wfile.flush()
                        except OSError:
                            break
                        time.sleep(0.15)
                elif self.path == "/api/":
                    body = b'{"message":"API running."}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

        srv = _TestServer(("127.0.0.1", 0), Handler)
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.testtoken123456"
            st, data, err, _ = HH.ha_request("http", "127.0.0.1", port, tok, "GET", "/api/", timeout=2.0)
            self.assertEqual(st, 200)
            self.assertEqual(err, "")
            self.assertEqual(data["message"], "API running.")

            # Redirect must be refused
            st2, _, err2, _ = HH.ha_request("http", "127.0.0.1", port, tok, "GET", "/api/redirect", timeout=2.0)
            self.assertEqual(st2, 302)
            self.assertIn("Redirect refused", err2)

            # Slow-trickle server must abort at total wall-clock deadline
            t0 = time.monotonic()
            st3, _, err3, _ = HH.ha_request("http", "127.0.0.1", port, tok, "GET", "/api/trickle", timeout=0.6)
            elapsed = time.monotonic() - t0
            self.assertEqual(st3, 0)
            self.assertIn("timed out", err3)
            self.assertLess(elapsed, 1.8)
        finally:
            srv.shutdown()
            srv.server_close()

        # Unconfigured CLI snapshot smoke test
        cli = subprocess.run(
            [sys.executable, "-B", str(HELPER_PATH), "snapshot"],
            capture_output=True, text=True, timeout=10, check=True,
        )
        self.assertTrue(json.loads(cli.stdout.strip())["ok"])

    def test_saved_token_never_reused_across_origin_change(self) -> None:
        received_requests: list[tuple[str, str | None]] = []

        class SpyHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                received_requests.append((self.path, self.headers.get("Authorization")))
                body = b'{"message":"API running."}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv_a = _TestServer(("127.0.0.1", 0), SpyHandler)
        srv_b = _TestServer(("127.0.0.1", 0), SpyHandler)
        port_a = srv_a.server_address[1]
        port_b = srv_b.server_address[1]
        th_a = threading.Thread(target=srv_a.serve_forever, daemon=True)
        th_b = threading.Thread(target=srv_b.serve_forever, daemon=True)
        th_a.start()
        th_b.start()
        try:
            with tempfile.TemporaryDirectory() as td:
                cpath = os.path.join(td, "credentials.json")
                tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.originboundtoken1234"
                HH._write_creds({
                    "baseUrl": f"http://127.0.0.1:{port_a}",
                    "token": tok,
                    "pinnedFingerprint": "",
                }, creds_path=cpath)

                # Changing port with blank token must fail BEFORE sending any request to server B
                res_port = HH.cmd_save_config(
                    json.dumps({"url": f"http://127.0.0.1:{port_b}", "token": ""}),
                    creds_path=cpath,
                )
                self.assertFalse(res_port["ok"])
                self.assertIn("origin", res_port["error"].lower())
                self.assertEqual(received_requests, [])

                # Changing host (127.0.0.1 -> localhost) with blank token must also fail with zero requests
                res_host = HH.cmd_save_config(
                    json.dumps({"url": f"http://localhost:{port_a}", "token": ""}),
                    creds_path=cpath,
                )
                self.assertFalse(res_host["ok"])
                self.assertEqual(received_requests, [])

                # Changing scheme (http -> https) with blank token must also fail with zero requests
                res_scheme = HH.cmd_save_config(
                    json.dumps({"url": f"https://127.0.0.1:{port_a}", "token": ""}),
                    creds_path=cpath,
                )
                self.assertFalse(res_scheme["ok"])
                self.assertEqual(received_requests, [])

                # Same exact origin (e.g., re-saving/pinning on same scheme+host+port) succeeds
                res_same = HH.cmd_save_config(
                    json.dumps({"url": f"http://127.0.0.1:{port_a}", "token": ""}),
                    creds_path=cpath,
                )
                self.assertTrue(res_same["ok"])
                self.assertEqual(len(received_requests), 1)
        finally:
            srv_a.shutdown()
            srv_a.server_close()
            srv_b.shutdown()
            srv_b.server_close()


if __name__ == "__main__":
    unittest.main()
