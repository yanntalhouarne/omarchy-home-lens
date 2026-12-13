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
                "entity_id": "light.living_group",
                "state": "on",
                "attributes": {
                    "friendly_name": "Living Lights",
                    "brightness": 204,
                    "supported_color_modes": ["rgb", "color_temp"],
                    "rgb_color": [255, 128, 0],
                    "color_temp_kelvin": 2700,
                    "min_color_temp_kelvin": 2200,
                    "max_color_temp_kelvin": 6500,
                    "effect_list": ["Candle", "Aurora"],
                    "effect": "Candle",
                    "entity_id": ["light.desk", "light.floor"],
                },
            },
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
                "state": "unknown",
                "attributes": {
                    "friendly_name": "Movie Night",
                    "group_name": "Living Room",
                    "entity_id": ["light.living_group"],
                },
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
        self.assertEqual(len(parsed["devices"]), 3)
        self.assertEqual(parsed["devices"][0]["entityId"], "light.living_group")
        self.assertTrue(parsed["devices"][0]["isGroup"])
        self.assertEqual(parsed["devices"][0]["memberCount"], 2)
        self.assertEqual(parsed["devices"][0]["memberIds"], ["light.desk", "light.floor"])
        self.assertTrue(parsed["devices"][0]["supportsColor"])
        self.assertTrue(parsed["devices"][0]["supportsColorTemp"])
        self.assertEqual(parsed["devices"][0]["rgbHex"], "#ff8000")
        self.assertEqual(parsed["devices"][0]["colorTempKelvin"], 2700)
        self.assertEqual(parsed["devices"][0]["minKelvin"], 2200)
        self.assertEqual(parsed["devices"][0]["effects"], ["Candle", "Aurora"])
        self.assertEqual(parsed["devices"][0]["effect"], "Candle")
        self.assertEqual(parsed["devices"][1]["entityId"], "light.desk")
        self.assertFalse(parsed["devices"][1]["isGroup"])
        self.assertEqual(parsed["devices"][1]["brightnessPct"], 50)
        self.assertTrue(parsed["devices"][2]["guarded"])
        self.assertEqual(len(parsed["thermostats"]), 1)
        self.assertEqual(len(parsed["sensors"]), 1)
        self.assertEqual(len(parsed["scenes"]), 1)
        self.assertEqual(parsed["scenes"][0]["groupName"], "Living Room")
        self.assertEqual(parsed["scenes"][0]["targetEntityIds"], ["light.living_group"])
        self.assertEqual(parsed["scenes"][0]["targetCount"], 1)
        self.assertFalse(parsed["scenes"][0]["targetsTruncated"])
        self.assertEqual(parsed["summary"]["lightsOn"], 2)
        self.assertEqual(parsed["summary"]["lightsTotal"], 2)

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

            # Bulk entityIds refused for non-brightness / non-light entities
            r4 = HH.cmd_call_service(json.dumps({"domain": "lock", "service": "unlock", "entityIds": ["lock.front_door"]}), creds_path=cpath)
            self.assertFalse(r4["ok"])
            r5 = HH.cmd_call_service(json.dumps({"domain": "light", "service": "turn_on", "entityIds": ["light.a", "switch.b"], "brightnessPct": 50}), creds_path=cpath)
            self.assertFalse(r5["ok"])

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

    def test_multi_instance_switch_origin_binding_migration_and_bounded_clipboard(self) -> None:
        calls_a: list[tuple[str, str]] = []
        calls_b: list[tuple[str, str]] = []

        def make_handler(label: str, log_list: list[tuple[str, str]], expected_tok: str):
            class InstHandler(http.server.BaseHTTPRequestHandler):
                def log_message(self, fmt: str, *args: object) -> None:
                    pass

                def _send(self, code: int, obj: object) -> None:
                    body = json.dumps(obj).encode("utf-8")
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def do_GET(self) -> None:
                    if self.headers.get("Authorization") != f"Bearer {expected_tok}":
                        self._send(401, {})
                        return
                    if self.path == "/api/":
                        self._send(200, {"message": f"API {label}"})
                    elif self.path == "/api/states":
                        self._send(200, [{
                            "entity_id": "light.main",
                            "state": "on",
                            "attributes": {"friendly_name": f"{label} Light"},
                        }])
                    else:
                        self._send(404, {})

                def do_POST(self) -> None:
                    if self.headers.get("Authorization") != f"Bearer {expected_tok}":
                        self._send(401, {})
                        return
                    length = int(self.headers.get("Content-Length") or "0")
                    _ = self.rfile.read(length) if length > 0 else b""
                    log_list.append((self.path, expected_tok))
                    self._send(200, [])

            return InstHandler

        tok_a = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.instanceA_token_1234"
        tok_b = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.instanceB_token_5678"
        srv_a = _TestServer(("127.0.0.1", 0), make_handler("Home", calls_a, tok_a))
        srv_b = _TestServer(("127.0.0.1", 0), make_handler("Cabin", calls_b, tok_b))
        port_a = srv_a.server_address[1]
        port_b = srv_b.server_address[1]
        threading.Thread(target=srv_a.serve_forever, daemon=True).start()
        threading.Thread(target=srv_b.serve_forever, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as td:
                cpath = os.path.join(td, "credentials.json")
                url_a = f"http://127.0.0.1:{port_a}"
                url_b = f"http://127.0.0.1:{port_b}"

                # 1. Legacy v1 single-instance file auto-migrates cleanly on read
                with open(cpath, "w", encoding="utf-8") as fh:
                    json.dump({"version": 1, "baseUrl": url_a, "token": tok_a, "pinnedFingerprint": ""}, fh)
                os.chmod(cpath, 0o600)
                snap_v1 = HH.cmd_snapshot(creds_path=cpath)
                self.assertTrue(snap_v1["ok"], snap_v1)
                self.assertEqual(snap_v1["activeInstanceId"], "default")
                self.assertEqual(len(snap_v1["instances"]), 1)
                self.assertEqual(snap_v1["devices"][0]["name"], "Home Light")

                # 2. Add second Home Assistant instance ("Cabin")
                add_b = HH.cmd_save_config(
                    json.dumps({"name": "Cabin", "url": url_b, "token": tok_b, "addNew": True}),
                    creds_path=cpath,
                )
                self.assertTrue(add_b["ok"], add_b)
                id_b = add_b["activeInstanceId"]
                self.assertEqual(add_b["activeInstanceName"], "Cabin")
                self.assertEqual(len(add_b["instances"]), 2)
                self.assertNotIn("token", json.dumps(add_b["instances"]))

                # Snapshot now returns Cabin entities; stale expected-instance/url is rejected before network!
                snap_b = HH.cmd_snapshot(creds_path=cpath, expected_instance=id_b, expected_url=url_b)
                self.assertTrue(snap_b["ok"], snap_b)
                self.assertEqual(snap_b["devices"][0]["name"], "Cabin Light")
                stale_s = HH.cmd_snapshot(creds_path=cpath, expected_instance="default", expected_url=url_a)
                self.assertFalse(stale_s["ok"])
                self.assertTrue(stale_s.get("staleOrigin"))

                # 3. call-service MUST refuse readOnly, missing context, or mismatched instance/origin!
                ro_res = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "toggle", "entityId": "light.main",
                    "expectedInstanceId": id_b, "expectedBaseUrl": url_b, "readOnly": True,
                }), creds_path=cpath)
                self.assertFalse(ro_res["ok"])
                mismatch_res = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "toggle", "entityId": "light.main",
                    "expectedInstanceId": "default", "expectedBaseUrl": url_a,
                }), creds_path=cpath)
                self.assertFalse(mismatch_res["ok"])
                self.assertTrue(mismatch_res.get("staleOrigin"))
                self.assertEqual(calls_a, [])
                self.assertEqual(calls_b, [])

                # Matching active instance (Cabin) calls ONLY Cabin (including batch light brightness/color/temp/effect)!
                ok_b = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "toggle", "entityId": "light.main",
                    "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertTrue(ok_b["ok"], ok_b)
                ok_batch = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityIds": ["light.main", "light.desk"],
                    "brightnessPct": 50, "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertTrue(ok_batch["ok"], ok_batch)
                ok_rgb = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityIds": ["light.main", "light.desk"],
                    "rgbColor": [255, 140, 0], "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertTrue(ok_rgb["ok"], ok_rgb)
                ok_ct = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityId": "light.main",
                    "colorTempKelvin": 2700, "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertTrue(ok_ct["ok"], ok_ct)
                ok_eff = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityId": "light.main",
                    "effect": "Aurora", "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertTrue(ok_eff["ok"], ok_eff)
                # Reject conflicting rgbColor + colorTempKelvin, out-of-range RGB/Kelvin, and control chars in effect
                bad_both = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityId": "light.main",
                    "rgbColor": [255, 0, 0], "colorTempKelvin": 2700,
                    "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertFalse(bad_both["ok"])
                bad_rgb = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityId": "light.main",
                    "rgbColor": [300, 0, 0], "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertFalse(bad_rgb["ok"])
                bad_ct = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityId": "light.main",
                    "colorTempKelvin": 500, "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertFalse(bad_ct["ok"])
                bad_eff = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "turn_on", "entityId": "light.main",
                    "effect": "Bad\nEffect", "expectedInstanceId": id_b, "expectedBaseUrl": url_b,
                }), creds_path=cpath)
                self.assertFalse(bad_eff["ok"])
                self.assertEqual(len(calls_b), 5)
                self.assertEqual(calls_a, [])

                # 4. Switch active instance back to "default" (Home) and call Home!
                sel_a = HH.cmd_select_instance("default", creds_path=cpath)
                self.assertTrue(sel_a["ok"], sel_a)
                self.assertEqual(sel_a["activeInstanceId"], "default")
                ok_a = HH.cmd_call_service(json.dumps({
                    "domain": "light", "service": "toggle", "entityId": "light.main",
                    "expectedInstanceId": "default", "expectedBaseUrl": url_a,
                }), creds_path=cpath)
                self.assertTrue(ok_a["ok"], ok_a)
                self.assertEqual(len(calls_a), 1)

                # 4b. Instant same-origin rename of Cabin keeps Home active and updates Cabin's label
                ren_b = HH.cmd_save_config(
                    json.dumps({"id": id_b, "name": "Lake Cabin", "url": url_b, "token": ""}),
                    creds_path=cpath,
                )
                self.assertTrue(ren_b["ok"], ren_b)
                self.assertTrue(ren_b.get("renamedOnly"))
                self.assertEqual(ren_b["activeInstanceId"], "default")
                cabin_entry = next(i for i in ren_b["instances"] if i["id"] == id_b)
                self.assertEqual(cabin_entry["name"], "Lake Cabin")

                # 5. Remove Cabin -> Home remains; remove Home -> file unlinked cleanly
                rem_b = HH.cmd_remove_instance(id_b, creds_path=cpath)
                self.assertTrue(rem_b["ok"], rem_b)
                self.assertTrue(rem_b["configured"])
                self.assertEqual(len(rem_b["instances"]), 1)
                rem_a = HH.cmd_remove_instance("default", creds_path=cpath)
                self.assertTrue(rem_a["ok"], rem_a)
                self.assertFalse(rem_a["configured"])
                self.assertFalse(os.path.exists(cpath))

                # 6. Bounded clipboard token helper rejects oversized, short, and stalled clipboard offers
                good_c = HH.cmd_read_token_clipboard(argv_override=[sys.executable, "-c", f"print({tok_a!r})"])
                self.assertTrue(good_c["ok"], good_c)
                self.assertEqual(good_c["token"], tok_a)
                big_c = HH.cmd_read_token_clipboard(argv_override=[sys.executable, "-c", "print('A' * 2048)"], max_bytes=1024)
                self.assertFalse(big_c["ok"])
                self.assertIn("size limit", big_c["error"].lower())
                short_c = HH.cmd_read_token_clipboard(argv_override=[sys.executable, "-c", "print('too-short')"])
                self.assertFalse(short_c["ok"])
                t0 = time.monotonic()
                to_c = HH.cmd_read_token_clipboard(argv_override=[sys.executable, "-c", "import time; time.sleep(5)"], timeout=0.4)
                self.assertFalse(to_c["ok"])
                self.assertLess(time.monotonic() - t0, 1.5)
        finally:
            srv_a.shutdown()
            srv_a.server_close()
            srv_b.shutdown()
            srv_b.server_close()

    def test_save_rejected_if_store_cleared_while_connecting(self) -> None:
        tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.concurrent_clear_tok"
        with tempfile.TemporaryDirectory() as td:
            cpath = os.path.join(td, "credentials.json")

            class RaceHandler(http.server.BaseHTTPRequestHandler):
                def log_message(self, fmt: str, *args: object) -> None:
                    pass

                def do_GET(self) -> None:
                    # Simulate Disconnect clearing credentials while Connect is checking /api/
                    HH.cmd_clear_config(creds_path=cpath)
                    body = b'{"message":"API running."}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            srv = _TestServer(("127.0.0.1", 0), RaceHandler)
            port = srv.server_address[1]
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                url = f"http://127.0.0.1:{port}"
                HH._write_creds({"id": "default", "name": "Home", "baseUrl": url, "token": tok, "pinnedFingerprint": ""}, creds_path=cpath)
                res = HH.cmd_save_config(json.dumps({"name": "Home 2", "url": url, "token": tok, "addNew": True}), creds_path=cpath)
                self.assertFalse(res["ok"])
                self.assertTrue(res.get("staleStore"))
                # Cleared credentials MUST NOT be restored!
                self.assertFalse(os.path.exists(cpath))
            finally:
                srv.shutdown()
                srv.server_close()


if __name__ == "__main__":
    unittest.main()
