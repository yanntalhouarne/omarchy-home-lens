#!/usr/bin/env python3
"""
HomeLens helper for Omarchy.

Pure Python 3 stdlib only. Connects to Home Assistant's REST API with strict
no-redirect HTTP(S) handling, total wall-clock deadlines, byte-capped reads,
system CA / custom ca.pem / explicit TOFU SHA-256 TLS pinning, private-LAN HTTP
guard, allow-listed smart-home services, and 0600 stdin-only token storage.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import selectors
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
from typing import Any

CONFIG_DIR = os.path.expanduser("~/.config/omarchy/home-lens")
CREDS_PATH = os.path.join(CONFIG_DIR, "credentials.json")
CA_PATH = os.path.join(CONFIG_DIR, "ca.pem")

MAX_RESPONSE_BYTES = 4 * 1024 * 1024
READ_CHUNK_BYTES = 16384
MAX_DEVICES = 200
MAX_SENSORS = 80
MAX_SCENES = 80

HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
ENTITY_ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}\.[a-z0-9_]{1,96}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")

ALLOWED_SERVICES: dict[str, set[str]] = {
    "light": {"toggle", "turn_on", "turn_off"},
    "switch": {"toggle", "turn_on", "turn_off"},
    "input_boolean": {"toggle", "turn_on", "turn_off"},
    "fan": {"toggle", "turn_on", "turn_off"},
    "lock": {"lock", "unlock"},
    "cover": {"open_cover", "close_cover", "stop_cover"},
    "climate": {"set_temperature", "set_hvac_mode"},
    "scene": {"turn_on"},
    "script": {"turn_on"},
}

SENSOR_CLASSES = {
    "temperature", "humidity", "power", "energy", "battery",
    "illuminance", "carbon_dioxide", "pm25", "pressure",
}
BINARY_CLASSES = {
    "door", "window", "motion", "occupancy", "presence",
    "moisture", "smoke", "gas", "garage_door", "lock",
}


def clean_text(raw: Any, max_len: int = 100) -> str:
    s = re.sub(r"[\x00-\x1f\x7f]+", " ", str("" if raw is None else raw)).strip()
    if len(s) > max_len:
        return s[: max(1, max_len - 1)] + "…"
    return s


def normalize_fingerprint(raw: Any) -> str:
    s = re.sub(r"[:\s-]", "", str(raw or "").strip()).lower()
    return s if SHA256_RE.match(s) else ""


def format_fingerprint(hex_str: str) -> str:
    norm = normalize_fingerprint(hex_str)
    if not norm:
        return ""
    return ":".join(norm[i : i + 2].upper() for i in range(0, 64, 2))


CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")


def is_private_host(host: str) -> bool:
    """Allow plaintext HTTP strictly on loopback, RFC1918/CGNAT private IPs, or mDNS .local."""
    low = (host or "").strip().lower()
    if not low:
        return False
    if low == "localhost" or low.endswith(".local") or low.endswith(".lan") or low.endswith(".home"):
        return True
    try:
        ip = ipaddress.ip_address(low)
        if isinstance(ip, ipaddress.IPv4Address) and ip in CGNAT_NET:
            return True
        return bool(ip.is_private or ip.is_loopback or ip.is_link_local)
    except ValueError:
        return False


def parse_ha_url(raw: str) -> tuple[str, str, int, str]:
    """
    Validate and split a Home Assistant base URL into (scheme, host, port, error).
    Enforces HTTPS for public hosts; permits HTTP only on private LAN/VPN/loopback hosts.
    """
    s = str(raw or "").strip().rstrip("/")
    if not s:
        return "", "", 0, "Enter your Home Assistant URL."
    if "://" not in s:
        s = "https://" + s
    try:
        u = urllib.parse.urlparse(s)
    except ValueError:
        return "", "", 0, "Invalid Home Assistant URL."
    scheme = (u.scheme or "").lower()
    if scheme not in ("https", "http"):
        return "", "", 0, "Only https:// (or private LAN http://) URLs are supported."
    host = (u.hostname or "").strip()
    if not host or host.startswith("-") or not HOST_RE.match(host):
        return "", "", 0, "Invalid Home Assistant hostname or IP."
    if u.username or u.password or u.query or u.fragment or (u.path and u.path != "/"):
        return "", "", 0, "Enter only the base URL (e.g. https://home.example.com or http://192.168.1.50:8123)."
    try:
        port = u.port or (443 if scheme == "https" else 8123)
    except ValueError:
        return "", "", 0, "Invalid port number."
    if not (1 <= port <= 65535):
        return "", "", 0, "Port must be between 1 and 65535."
    if scheme == "http" and not is_private_host(host):
        return "", "", 0, "Plaintext HTTP is only allowed for private LAN/VPN hosts — use https:// for public domains."
    return scheme, host, port, ""


def format_base_url(scheme: str, host: str, port: int) -> str:
    default_port = 443 if scheme == "https" else 80
    return f"{scheme}://{host}" if port == default_port else f"{scheme}://{host}:{port}"


def is_valid_token(raw: Any) -> bool:
    s = str(raw or "").strip()
    return 16 <= len(s) <= 1024 and not any(ch in s for ch in ("\r", "\n", "\x00", " "))


def _read_creds(creds_path: str = CREDS_PATH) -> dict[str, Any] | None:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(creds_path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 16384:
            return None
        if (st.st_mode & 0o077) != 0:
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
            return None
        with os.fdopen(fd, "r", encoding="utf-8") as fh:
            fd = -1
            data = json.load(fh)
        if not isinstance(data, dict):
            return None
        scheme, host, port, err = parse_ha_url(str(data.get("baseUrl") or ""))
        token = str(data.get("token") or "").strip()
        if err or not is_valid_token(token):
            return None
        return {
            "scheme": scheme,
            "host": host,
            "port": port,
            "baseUrl": format_base_url(scheme, host, port),
            "token": token,
            "pinnedFingerprint": normalize_fingerprint(data.get("pinnedFingerprint") or ""),
        }
    except (OSError, ValueError):
        return None
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def _write_creds(rec: dict[str, Any], creds_path: str = CREDS_PATH) -> None:
    parent = os.path.dirname(creds_path) or "."
    if os.path.islink(parent):
        raise OSError("Refusing to write credentials into a symlinked directory.")
    os.makedirs(parent, mode=0o700, exist_ok=True)
    pst = os.lstat(parent)
    if not stat.S_ISDIR(pst.st_mode) or pst.st_uid != os.getuid():
        raise OSError("Refusing to write credentials into an untrusted directory.")
    try:
        os.chmod(parent, 0o700)
    except OSError:
        pass
    fd, tmp = tempfile.mkstemp(prefix=".ha-creds-", suffix=".tmp", dir=parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            json.dump({
                "version": 1,
                "baseUrl": rec["baseUrl"],
                "token": rec["token"],
                "pinnedFingerprint": normalize_fingerprint(rec.get("pinnedFingerprint") or ""),
            }, fh, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, creds_path)
    except Exception:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


class _PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection verifying peer leaf certificate SHA-256 before any HTTP bytes are sent."""

    def __init__(self, host: str, port: int, pinned_hex: str, timeout: float = 5.0) -> None:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        super().__init__(host, port=port, timeout=timeout, context=ctx)
        self._pinned_hex = normalize_fingerprint(pinned_hex)

    def connect(self) -> None:
        super().connect()
        assert self.sock is not None
        der = self.sock.getpeercert(binary_form=True)
        if not der:
            self.close()
            raise ssl.SSLCertVerificationError("Peer presented no certificate.")
        actual = hashlib.sha256(der).hexdigest().lower()
        if not self._pinned_hex or not hmac.compare_digest(actual, self._pinned_hex):
            self.close()
            raise ssl.SSLCertVerificationError("Certificate fingerprint mismatch.")


def inspect_peer_certificate(host: str, port: int, timeout: float = 3.5) -> dict[str, Any]:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    try:
        with socket.create_connection((host, port), timeout=timeout) as raw_sock:
            raw_sock.settimeout(timeout)
            with ctx.wrap_socket(raw_sock, server_hostname=host) as tls_sock:
                der = tls_sock.getpeercert(binary_form=True)
                if not der:
                    return {"ok": False}
                fp = hashlib.sha256(der).hexdigest().lower()
                return {"ok": True, "fingerprintHex": fp, "fingerprint": format_fingerprint(fp)}
    except OSError:
        return {"ok": False}


def _remaining_deadline(deadline: float) -> float:
    rem = deadline - time.monotonic()
    if rem <= 0:
        raise TimeoutError("Request total deadline exceeded.")
    return rem


def _read_response_with_deadline(
    resp: http.client.HTTPResponse,
    conn: http.client.HTTPConnection,
    max_bytes: int,
    deadline: float,
) -> tuple[bytes, bool]:
    chunks: list[bytes] = []
    total = 0
    while True:
        rem = _remaining_deadline(deadline)
        if conn.sock is not None:
            conn.sock.settimeout(max(0.05, rem))
        want = min(READ_CHUNK_BYTES, max_bytes + 1 - total)
        if want <= 0:
            return b"", True
        part = resp.read1(want) if hasattr(resp, "read1") else resp.read(want)
        if not part:
            break
        total += len(part)
        if total > max_bytes:
            return b"", True
        chunks.append(part)
        if time.monotonic() >= deadline:
            raise TimeoutError("Request total deadline exceeded.")
    return b"".join(chunks), False


def ha_request(
    scheme: str,
    host: str,
    port: int,
    token: str,
    method: str,
    api_path: str,
    body_obj: dict[str, Any] | None = None,
    pinned_hex: str = "",
    ca_path: str = CA_PATH,
    timeout: float = 5.5,
) -> tuple[int, Any, str, bool]:
    """
    Execute an authenticated Home Assistant REST call with strict no-redirect
    handling (http.client never auto-follows redirects) and a hard wall-clock deadline.
    Returns (status, json_data, error_msg, tls_untrusted).
    """
    deadline = time.monotonic() + max(0.3, float(timeout))
    conn: http.client.HTTPConnection | None = None
    try:
        sock_timeout = _remaining_deadline(deadline)
        if scheme == "https":
            has_ca = os.path.isfile(ca_path) and not os.path.islink(ca_path)
            if has_ca:
                ctx = ssl.create_default_context(cafile=ca_path)
                conn = http.client.HTTPSConnection(host, port=port, timeout=sock_timeout, context=ctx)
            elif normalize_fingerprint(pinned_hex):
                conn = _PinnedHTTPSConnection(host, port=port, pinned_hex=pinned_hex, timeout=sock_timeout)
            else:
                ctx = ssl.create_default_context()
                conn = http.client.HTTPSConnection(host, port=port, timeout=sock_timeout, context=ctx)
        else:
            if not is_private_host(host):
                return 0, None, "Plaintext HTTP refused for non-private host.", False
            conn = http.client.HTTPConnection(host, port=port, timeout=sock_timeout)

        headers = {
            "Authorization": f"Bearer {token}",
            "Accept": "application/json",
            "User-Agent": "HomeLens/1.0",
        }
        payload: bytes | None = None
        if body_obj is not None:
            payload = json.dumps(body_obj).encode("utf-8")
            headers["Content-Type"] = "application/json"

        conn.connect()
        if conn.sock is not None:
            conn.sock.settimeout(max(0.05, _remaining_deadline(deadline)))
        conn.request(method, api_path, body=payload, headers=headers)
        if conn.sock is not None:
            conn.sock.settimeout(max(0.05, _remaining_deadline(deadline)))
        resp = conn.getresponse()
        if resp.status in (301, 302, 303, 307, 308):
            return resp.status, None, "Redirect refused for Bearer token safety — verify exact Home Assistant URL.", False
        raw, exceeded = _read_response_with_deadline(resp, conn, MAX_RESPONSE_BYTES, deadline)
        if exceeded:
            return resp.status, None, "Home Assistant response exceeded safety size limit.", False
        status = resp.status
        text = raw.decode("utf-8", "replace")
        try:
            parsed = json.loads(text) if text.strip() else {}
        except ValueError:
            parsed = {}
        if status == 401:
            return status, None, "Authentication failed (401) — check your Long-Lived Access Token.", False
        if status < 200 or status >= 300:
            return status, None, f"Home Assistant API error ({status}).", False
        return status, parsed, "", False
    except ssl.SSLCertVerificationError as exc:
        return 0, None, clean_text(str(exc), 140), True
    except ssl.SSLError as exc:
        msg = clean_text(str(exc), 140)
        untrusted = "certificate verify failed" in msg.lower() or "self-signed" in msg.lower()
        return 0, None, msg, untrusted
    except (socket.timeout, TimeoutError):
        return 0, None, f"Connection to {host}:{port} timed out.", False
    except OSError as exc:
        return 0, None, clean_text(str(exc), 140), False
    finally:
        if conn is not None:
            try:
                conn.close()
            except OSError:
                pass


def parse_ha_states(raw_states: Any) -> dict[str, Any]:
    """Classify Home Assistant /api/states into clean devices, thermostats, sensors, and scenes."""
    devices: list[dict[str, Any]] = []
    thermostats: list[dict[str, Any]] = []
    sensors: list[dict[str, Any]] = []
    scenes: list[dict[str, Any]] = []

    if not isinstance(raw_states, list):
        return {
            "devices": devices, "thermostats": thermostats, "sensors": sensors, "scenes": scenes,
            "summary": {"lightsOn": 0, "lightsTotal": 0, "devicesTotal": 0, "sensorsTotal": 0, "scenesTotal": 0},
        }

    for st in raw_states:
        if not isinstance(st, dict):
            continue
        eid = str(st.get("entity_id") or "").strip()
        if not ENTITY_ID_RE.match(eid):
            continue
        domain = eid.split(".", 1)[0]
        state_val = clean_text(st.get("state") or "", 40)
        if state_val.lower() in ("unavailable", "unknown", ""):
            continue
        attrs = st.get("attributes") if isinstance(st.get("attributes"), dict) else {}
        if attrs.get("hidden") or attrs.get("entity_category") == "diagnostic":
            continue
        name = clean_text(attrs.get("friendly_name") or eid.split(".", 1)[1].replace("_", " ").title(), 48)
        dev_class = str(attrs.get("device_class") or "").lower()

        if domain in ("light", "switch", "input_boolean", "fan", "lock", "cover"):
            is_on = state_val.lower() in ("on", "open", "unlocked")
            brightness_pct = -1
            dimmable = False
            if domain == "light":
                scm = attrs.get("supported_color_modes") or []
                if isinstance(scm, list) and any(m != "onoff" for m in scm):
                    dimmable = True
                if attrs.get("brightness") is not None:
                    dimmable = True
                    try:
                        brightness_pct = max(1, min(100, int(round((float(attrs["brightness"]) / 255.0) * 100.0))))
                    except (TypeError, ValueError):
                        brightness_pct = 100 if is_on else 0
                elif dimmable:
                    brightness_pct = 100 if is_on else 0
            devices.append({
                "entityId": eid,
                "domain": domain,
                "name": name,
                "state": state_val.lower(),
                "isOn": is_on,
                "dimmable": dimmable,
                "brightnessPct": brightness_pct,
                "guarded": domain in ("lock", "cover"),
            })
        elif domain == "climate":
            cur_t = attrs.get("current_temperature")
            tgt_t = attrs.get("temperature")
            unit = clean_text(attrs.get("temperature_unit") or "°C", 8)
            hvac_modes = [clean_text(m, 16) for m in (attrs.get("hvac_modes") or []) if m][:6]
            thermostats.append({
                "entityId": eid,
                "domain": "climate",
                "name": name,
                "hvacMode": state_val.lower(),
                "currentTemp": float(cur_t) if isinstance(cur_t, (int, float)) else None,
                "targetTemp": float(tgt_t) if isinstance(tgt_t, (int, float)) else None,
                "unit": unit,
                "hvacModes": hvac_modes,
            })
        elif domain == "sensor" and dev_class in SENSOR_CLASSES:
            unit = clean_text(attrs.get("unit_of_measurement") or "", 12)
            sensors.append({
                "entityId": eid,
                "domain": "sensor",
                "name": name,
                "deviceClass": dev_class,
                "value": state_val,
                "unit": unit,
                "active": False,
            })
        elif domain == "binary_sensor" and dev_class in BINARY_CLASSES:
            sensors.append({
                "entityId": eid,
                "domain": "binary_sensor",
                "name": name,
                "deviceClass": dev_class,
                "value": state_val.lower(),
                "unit": "",
                "active": state_val.lower() == "on",
            })
        elif domain in ("scene", "script"):
            scenes.append({
                "entityId": eid,
                "domain": domain,
                "name": name,
            })

    dom_ord = {"light": 0, "switch": 1, "input_boolean": 2, "fan": 3, "lock": 4, "cover": 5}
    devices.sort(key=lambda d: (0 if d["isOn"] else 1, dom_ord.get(d["domain"], 9), d["name"].lower()))
    thermostats.sort(key=lambda t: t["name"].lower())
    sensors.sort(key=lambda s: (0 if s["active"] else 1, s["deviceClass"], s["name"].lower()))
    scenes.sort(key=lambda sc: (0 if sc["domain"] == "scene" else 1, sc["name"].lower()))

    lights = [d for d in devices if d["domain"] == "light"]
    return {
        "devices": devices[:MAX_DEVICES],
        "thermostats": thermostats[:24],
        "sensors": sensors[:MAX_SENSORS],
        "scenes": scenes[:MAX_SCENES],
        "summary": {
            "lightsOn": sum(1 for l in lights if l["isOn"]),
            "lightsTotal": len(lights),
            "devicesTotal": len(devices),
            "sensorsTotal": len(sensors),
            "scenesTotal": len(scenes),
        },
    }


def _terminate_and_reap(proc: subprocess.Popen[bytes]) -> None:
    try:
        proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=2.0)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _run_bounded(argv: list[str], timeout: float = 2.0, max_bytes: int = 262144) -> str:
    try:
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return ""
    assert proc.stdout is not None
    sel = selectors.DefaultSelector()
    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)
    sel.register(fd, selectors.EVENT_READ)
    chunks: list[bytes] = []
    total = 0
    deadline = time.monotonic() + max(0.3, float(timeout))
    try:
        while sel.get_map():
            rem = deadline - time.monotonic()
            if rem <= 0:
                _terminate_and_reap(proc)
                return ""
            events = sel.select(timeout=min(0.2, rem))
            if not events:
                if proc.poll() is not None:
                    break
                continue
            for key, _ in events:
                try:
                    part = os.read(key.fileobj, 16384)
                except (BlockingIOError, OSError):
                    part = b""
                if not part:
                    sel.unregister(key.fileobj)
                    continue
                if total + len(part) > max_bytes:
                    _terminate_and_reap(proc)
                    return ""
                chunks.append(part)
                total += len(part)
        return b"".join(chunks).decode("utf-8", errors="replace")
    finally:
        sel.close()
        try:
            proc.stdout.close()
        except OSError:
            pass
        if proc.poll() is None:
            _terminate_and_reap(proc)


def _probe_ha_port(ip: str, label: str = "") -> dict[str, Any] | None:
    """Check if private LAN/VPN IP responds on Home Assistant port 8123 (HTTPS or HTTP)."""
    if not is_private_host(ip):
        return None
    try:
        with socket.create_connection((ip, 8123), timeout=0.6):
            pass
    except OSError:
        return None
    # Detect whether :8123 speaks TLS or private HTTP
    cert = inspect_peer_certificate(ip, 8123, timeout=1.0)
    if cert.get("ok"):
        return {
            "label": clean_text(label or ip, 40),
            "url": f"https://{ip}:8123",
            "https": True,
            "fingerprintHex": cert.get("fingerprintHex", ""),
            "fingerprint": cert.get("fingerprint", ""),
        }
    return {
        "label": clean_text(label or ip, 40),
        "url": f"http://{ip}:8123",
        "https": False,
        "fingerprintHex": "",
        "fingerprint": "",
    }


def cmd_discover() -> dict[str, Any]:
    candidates: dict[str, str] = {}
    avahi_bin = shutil.which("avahi-browse")
    if avahi_bin:
        out = _run_bounded([avahi_bin, "-t", "-r", "-p", "_home-assistant._tcp"], timeout=2.0)
        for line in out.splitlines():
            if not line.startswith("="):
                continue
            parts = line.split(";")
            if len(parts) >= 8 and parts[2] == "IPv4":
                ip = parts[7].strip()
                if is_private_host(ip):
                    candidates[ip] = clean_text(parts[3].replace("\\032", " "), 40)

    ip_bin = shutil.which("ip")
    if ip_bin:
        neigh_out = _run_bounded([ip_bin, "-j", "neigh", "show"], timeout=1.5)
        try:
            for item in json.loads(neigh_out or "[]"):
                if not isinstance(item, dict):
                    continue
                states = [str(s).upper() for s in (item.get("state") or [])]
                if "FAILED" in states or "INCOMPLETE" in states:
                    continue
                ip = str(item.get("dst") or "").strip()
                if is_private_host(ip) and ip not in candidates:
                    candidates[ip] = ip
                if len(candidates) >= 24:
                    break
        except ValueError:
            pass

    found: list[dict[str, Any]] = []
    if candidates:
        ex = concurrent.futures.ThreadPoolExecutor(max_workers=min(len(candidates), 10))
        futs = [ex.submit(_probe_ha_port, ip, lbl) for ip, lbl in candidates.items()]
        done, _ = concurrent.futures.wait(futs, timeout=3.2)
        for f in done:
            try:
                res = f.result()
                if res:
                    found.append(res)
            except Exception:
                pass
        ex.shutdown(wait=False, cancel_futures=True)

    found.sort(key=lambda x: x["label"].lower())
    return {"ok": True, "servers": found[:8]}


def cmd_snapshot(creds_path: str = CREDS_PATH, ca_path: str = CA_PATH) -> dict[str, Any]:
    creds = _read_creds(creds_path)
    if not creds:
        return {
            "ok": True,
            "configured": False,
            "connected": False,
            "baseUrl": "",
            "tlsUntrusted": False,
            "error": "",
            "devices": [],
            "thermostats": [],
            "sensors": [],
            "scenes": [],
            "summary": {"lightsOn": 0, "lightsTotal": 0, "devicesTotal": 0, "sensorsTotal": 0, "scenesTotal": 0},
        }
    status, data, err, untrusted = ha_request(
        creds["scheme"], creds["host"], creds["port"], creds["token"],
        "GET", "/api/states", None, creds["pinnedFingerprint"], ca_path, timeout=5.5,
    )
    if untrusted:
        cert = inspect_peer_certificate(creds["host"], creds["port"], timeout=3.5)
        return {
            "ok": False,
            "configured": True,
            "connected": False,
            "baseUrl": creds["baseUrl"],
            "tlsUntrusted": True,
            "fingerprintHex": cert.get("fingerprintHex", ""),
            "fingerprint": cert.get("fingerprint", ""),
            "error": err or "TLS certificate changed or untrusted.",
            "devices": [], "thermostats": [], "sensors": [], "scenes": [],
            "summary": {"lightsOn": 0, "lightsTotal": 0, "devicesTotal": 0, "sensorsTotal": 0, "scenesTotal": 0},
        }
    if err or status != 200:
        return {
            "ok": False,
            "configured": True,
            "connected": False,
            "baseUrl": creds["baseUrl"],
            "tlsUntrusted": False,
            "error": err or f"Home Assistant returned HTTP {status}.",
            "devices": [], "thermostats": [], "sensors": [], "scenes": [],
            "summary": {"lightsOn": 0, "lightsTotal": 0, "devicesTotal": 0, "sensorsTotal": 0, "scenesTotal": 0},
        }
    parsed = parse_ha_states(data)
    return {
        "ok": True,
        "configured": True,
        "connected": True,
        "baseUrl": creds["baseUrl"],
        "tlsUntrusted": False,
        "error": "",
        **parsed,
    }


def cmd_save_config(raw_stdin: str, creds_path: str = CREDS_PATH, ca_path: str = CA_PATH) -> dict[str, Any]:
    try:
        payload = json.loads(raw_stdin or "{}")
    except ValueError:
        return {"ok": False, "error": "Invalid JSON configuration payload."}
    if not isinstance(payload, dict):
        return {"ok": False, "error": "Invalid configuration payload."}

    existing = _read_creds(creds_path)
    raw_url = str(payload.get("url") or (existing["baseUrl"] if existing else "") or "").strip()
    scheme, host, port, uerr = parse_ha_url(raw_url)
    if uerr:
        return {"ok": False, "error": uerr}

    same_origin = bool(
        existing
        and existing["scheme"] == scheme
        and existing["host"].lower() == host.lower()
        and int(existing["port"]) == int(port)
    )
    raw_tok = str(payload.get("token") or "").strip()
    if raw_tok:
        tok = raw_tok
    elif same_origin and existing is not None:
        tok = str(existing["token"] or "").strip()
    else:
        return {
            "ok": False,
            "error": "Enter a fresh Long-Lived Access Token when configuring a different Home Assistant server origin.",
        }
    if not is_valid_token(tok):
        return {"ok": False, "error": "Enter a valid Home Assistant Long-Lived Access Token."}

    pin = normalize_fingerprint(payload.get("pinFingerprint") or "")
    if not pin and same_origin and existing is not None:
        pin = existing.get("pinnedFingerprint", "")

    status, _data, err, untrusted = ha_request(scheme, host, port, tok, "GET", "/api/", None, pin, ca_path, timeout=5.5)
    if untrusted:
        cert = inspect_peer_certificate(host, port, timeout=3.5)
        return {
            "ok": False,
            "tlsUntrusted": True,
            "baseUrl": format_base_url(scheme, host, port),
            "fingerprintHex": cert.get("fingerprintHex", ""),
            "fingerprint": cert.get("fingerprint", ""),
            "error": "Self-signed HTTPS certificate detected. Verify SHA-256 and click Trust & Pin.",
        }
    if err or status != 200:
        return {"ok": False, "error": err or f"Could not connect to Home Assistant ({status})."}

    rec = {"baseUrl": format_base_url(scheme, host, port), "token": tok, "pinnedFingerprint": pin}
    try:
        _write_creds(rec, creds_path)
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}
    return {"ok": True, "baseUrl": rec["baseUrl"]}


def cmd_clear_config(creds_path: str = CREDS_PATH) -> dict[str, Any]:
    try:
        if os.path.exists(creds_path):
            os.unlink(creds_path)
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 120)}
    return {"ok": True}


def cmd_call_service(raw_stdin: str, creds_path: str = CREDS_PATH, ca_path: str = CA_PATH) -> dict[str, Any]:
    try:
        payload = json.loads(raw_stdin or "{}")
    except ValueError:
        return {"ok": False, "error": "Invalid JSON payload."}
    if not isinstance(payload, dict):
        return {"ok": False, "error": "Invalid service payload."}

    domain = str(payload.get("domain") or "").strip().lower()
    service = str(payload.get("service") or "").strip().lower()
    if domain not in ALLOWED_SERVICES or service not in ALLOWED_SERVICES[domain]:
        return {"ok": False, "error": "Service not permitted."}

    entity_id = str(payload.get("entityId") or "").strip()
    if entity_id == "all":
        if not (domain == "light" and service == "turn_off"):
            return {"ok": False, "error": "Bulk 'all' target is only permitted for light.turn_off."}
    else:
        if not ENTITY_ID_RE.match(entity_id):
            return {"ok": False, "error": "Invalid entity ID."}
        if entity_id.split(".", 1)[0] != domain:
            return {"ok": False, "error": "Entity domain mismatch."}

    creds = _read_creds(creds_path)
    if not creds:
        return {"ok": False, "error": "Home Assistant is not configured."}

    body: dict[str, Any] = {"entity_id": entity_id}
    if domain == "light" and service == "turn_on" and payload.get("brightnessPct") is not None:
        try:
            bp = max(1, min(100, int(payload["brightnessPct"])))
            body["brightness_pct"] = bp
        except (TypeError, ValueError):
            pass
    if domain == "climate" and service == "set_temperature" and payload.get("temperature") is not None:
        try:
            body["temperature"] = round(float(payload["temperature"]), 1)
        except (TypeError, ValueError):
            return {"ok": False, "error": "Invalid target temperature."}

    status, _data, err, _ = ha_request(
        creds["scheme"], creds["host"], creds["port"], creds["token"],
        "POST", f"/api/services/{domain}/{service}", body, creds["pinnedFingerprint"], ca_path, timeout=6.0,
    )
    if err or status < 200 or status >= 300:
        return {"ok": False, "error": err or f"Service call failed ({status})."}
    return {"ok": True, "entityId": entity_id, "service": service}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="home_helper.py", add_help=False)
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("snapshot")
    sub.add_parser("discover")
    sub.add_parser("save-config")
    sub.add_parser("clear-config")
    sub.add_parser("call-service")

    try:
        ns = parser.parse_args(argv)
    except SystemExit:
        print(json.dumps({"ok": False, "error": "Invalid arguments."}))
        return 1

    if ns.cmd == "snapshot":
        res = cmd_snapshot()
    elif ns.cmd == "discover":
        res = cmd_discover()
    elif ns.cmd == "save-config":
        res = cmd_save_config(sys.stdin.read(8192))
    elif ns.cmd == "clear-config":
        res = cmd_clear_config()
    elif ns.cmd == "call-service":
        res = cmd_call_service(sys.stdin.read(4096))
    else:
        res = {"ok": False, "error": "Unknown command."}

    print(json.dumps(res, ensure_ascii=False))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
