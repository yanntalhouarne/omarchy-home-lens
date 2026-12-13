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
import contextlib
import fcntl
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import secrets
import selectors
import shutil
import signal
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
MAX_CREDS_BYTES = 65536
MAX_INSTANCES = 8
READ_CHUNK_BYTES = 16384
MAX_DEVICES = 200
MAX_SENSORS = 80
MAX_SCENES = 80

HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
ENTITY_ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}\.[a-z0-9_]{1,96}$")
INSTANCE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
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
COLOR_MODES = {"rgb", "rgbw", "rgbww", "hs", "xy"}
EFFECT_MAX_LEN = 64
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


def _origin_tuple(scheme: str, host: str, port: int) -> tuple[str, str, int]:
    return (str(scheme or "").lower(), str(host or "").lower(), int(port))


def _default_instance_name(host: str) -> str:
    h = clean_text(host or "", 28)
    return h or "Home Assistant"


def _make_instance_id(name: str, host: str, existing_ids: set[str]) -> str:
    base = re.sub(r"[^a-z0-9]+", "-", str(name or host or "ha").lower()).strip("-")[:18] or "ha"
    for _ in range(16):
        cand = f"{base}-{secrets.token_hex(3)}"
        if INSTANCE_ID_RE.match(cand) and cand not in existing_ids:
            return cand
    return f"ha-{secrets.token_hex(6)}"


def _normalize_instance_entry(raw: Any, fallback_id: str = "default") -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    scheme, host, port, err = parse_ha_url(str(raw.get("baseUrl") or ""))
    token = str(raw.get("token") or "").strip()
    if err or not is_valid_token(token):
        return None
    raw_id = str(raw.get("id") or fallback_id).strip().lower()
    inst_id = raw_id if INSTANCE_ID_RE.match(raw_id) else fallback_id
    inst_name = clean_text(raw.get("name") or _default_instance_name(host), 28)
    return {
        "id": inst_id,
        "name": inst_name,
        "scheme": scheme,
        "host": host,
        "port": port,
        "baseUrl": format_base_url(scheme, host, port),
        "token": token,
        "pinnedFingerprint": normalize_fingerprint(raw.get("pinnedFingerprint") or ""),
    }


def _public_instances(store: dict[str, Any] | None) -> list[dict[str, Any]]:
    if not store:
        return []
    active_id = str(store.get("activeId") or "")
    out: list[dict[str, Any]] = []
    for inst in store.get("instances") or []:
        out.append({
            "id": inst["id"],
            "name": inst["name"],
            "baseUrl": inst["baseUrl"],
            "active": inst["id"] == active_id,
        })
    return out


def _active_instance(store: dict[str, Any] | None) -> dict[str, Any] | None:
    if not store:
        return None
    insts = store.get("instances") or []
    if not insts:
        return None
    active_id = str(store.get("activeId") or "")
    for inst in insts:
        if inst["id"] == active_id:
            return inst
    return insts[0]


def _read_store(creds_path: str = CREDS_PATH) -> tuple[dict[str, Any] | None, str]:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(creds_path, flags)
    except OSError:
        return None, ""
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > MAX_CREDS_BYTES:
            return None, ""
        if (st.st_mode & 0o077) != 0:
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
            return None, "permissive_remediated"
        with os.fdopen(fd, "r", encoding="utf-8") as fh:
            fd = -1
            data = json.load(fh)
        if not isinstance(data, dict):
            return None, ""

        instances: list[dict[str, Any]] = []
        seen_ids: set[str] = set()
        if isinstance(data.get("instances"), list):
            for idx, item in enumerate(data["instances"][:MAX_INSTANCES]):
                ent = _normalize_instance_entry(item, fallback_id=f"ha-{idx + 1}")
                if ent and ent["id"] not in seen_ids:
                    seen_ids.add(ent["id"])
                    instances.append(ent)
            if not instances:
                return None, ""
            raw_active = str(data.get("activeId") or "").strip().lower()
            active_id = raw_active if raw_active in seen_ids else instances[0]["id"]
            return {"version": 2, "activeId": active_id, "instances": instances}, ""

        # Legacy v1 single-instance migration
        ent = _normalize_instance_entry(data, fallback_id="default")
        if not ent:
            return None, ""
        return {"version": 2, "activeId": ent["id"], "instances": [ent]}, ""
    except (OSError, ValueError):
        return None, ""
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def _read_creds(creds_path: str = CREDS_PATH) -> dict[str, Any] | None:
    store, _ = _read_store(creds_path)
    return _active_instance(store)


def _ensure_private_parent(creds_path: str) -> str:
    parent = os.path.dirname(creds_path) or "."
    if os.path.islink(parent):
        raise OSError("Refusing to use a symlinked credentials directory.")
    os.makedirs(parent, mode=0o700, exist_ok=True)
    pst = os.lstat(parent)
    if not stat.S_ISDIR(pst.st_mode) or pst.st_uid != os.getuid():
        raise OSError("Refusing to use an untrusted credentials directory.")
    try:
        os.chmod(parent, 0o700)
    except OSError:
        pass
    return parent


@contextlib.contextmanager
def _store_lock(creds_path: str = CREDS_PATH):
    parent = _ensure_private_parent(creds_path)
    lock_path = os.path.join(parent, ".ha-creds.lock")
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(lock_path, flags, 0o600)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            raise OSError("Refusing to use an untrusted lock file.")
        try:
            os.fchmod(fd, 0o600)
        except OSError:
            pass
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


def _store_state_token(creds_path: str = CREDS_PATH) -> tuple[str, int, int, str]:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(creds_path, flags)
    except FileNotFoundError:
        return ("missing", 0, 0, "")
    except OSError:
        return ("unreadable", 0, 0, "")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > MAX_CREDS_BYTES:
            return ("invalid", int(st.st_ino), int(st.st_size), "")
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            raw = fh.read(MAX_CREDS_BYTES + 1)
        return ("present", int(st.st_ino), int(st.st_size), hashlib.sha256(raw).hexdigest())
    except OSError:
        return ("unreadable", 0, 0, "")
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def _unlink_creds_unlocked(creds_path: str = CREDS_PATH) -> dict[str, Any]:
    try:
        os.unlink(creds_path)
    except FileNotFoundError:
        pass
    except OSError as exc:
        return {"ok": False, "configured": os.path.exists(creds_path), "error": clean_text(str(exc), 120)}
    if os.path.exists(creds_path):
        return {"ok": False, "configured": True, "error": "Credentials file still exists after deletion."}
    return {"ok": True, "configured": False, "activeInstanceId": "", "activeInstanceName": "", "baseUrl": "", "instances": []}


def _write_store(store: dict[str, Any], creds_path: str = CREDS_PATH) -> None:
    parent = _ensure_private_parent(creds_path)
    out_instances: list[dict[str, Any]] = []
    for inst in (store.get("instances") or [])[:MAX_INSTANCES]:
        out_instances.append({
            "id": str(inst["id"]),
            "name": clean_text(inst.get("name") or "Home Assistant", 28),
            "baseUrl": str(inst["baseUrl"]),
            "token": str(inst["token"]),
            "pinnedFingerprint": normalize_fingerprint(inst.get("pinnedFingerprint") or ""),
        })
    active_id = str(store.get("activeId") or (out_instances[0]["id"] if out_instances else ""))
    fd, tmp = tempfile.mkstemp(prefix=".ha-creds-", suffix=".tmp", dir=parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            json.dump({
                "version": 2,
                "activeId": active_id,
                "instances": out_instances,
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


def _write_creds(rec: dict[str, Any], creds_path: str = CREDS_PATH) -> None:
    ent = _normalize_instance_entry(rec, fallback_id=str(rec.get("id") or "default"))
    if not ent:
        raise ValueError("Invalid credential record.")
    _write_store({"version": 2, "activeId": ent["id"], "instances": [ent]}, creds_path)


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
        low_state = state_val.lower()
        if low_state in ("unavailable", ""):
            continue
        # Home Assistant scenes and scripts report state "unknown" until their first activation.
        if low_state == "unknown" and domain not in ("scene", "script"):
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
            is_group = False
            member_count = 0
            member_ids: list[str] = []
            supports_color = False
            supports_color_temp = False
            rgb_hex = ""
            color_temp_kelvin = 0
            min_kelvin = 2000
            max_kelvin = 6500
            effects: list[str] = []
            cur_effect = ""
            if domain == "light":
                raw_scm = attrs.get("supported_color_modes") or []
                scm = [str(m).strip().lower() for m in raw_scm if m] if isinstance(raw_scm, list) else []
                if any(m != "onoff" for m in scm):
                    dimmable = True
                if any(m in COLOR_MODES for m in scm):
                    supports_color = True
                if "color_temp" in scm:
                    supports_color_temp = True
                if attrs.get("brightness") is not None:
                    dimmable = True
                    try:
                        brightness_pct = max(1, min(100, int(round((float(attrs["brightness"]) / 255.0) * 100.0))))
                    except (TypeError, ValueError):
                        brightness_pct = 100 if is_on else 0
                elif dimmable:
                    brightness_pct = 100 if is_on else 0

                raw_rgb = attrs.get("rgb_color")
                if isinstance(raw_rgb, (list, tuple)) and len(raw_rgb) == 3:
                    try:
                        r, g, b = (max(0, min(255, int(round(float(c))))) for c in raw_rgb)
                        rgb_hex = f"#{r:02x}{g:02x}{b:02x}"
                        if not scm:
                            supports_color = True
                    except (TypeError, ValueError):
                        pass

                raw_k = attrs.get("color_temp_kelvin")
                if raw_k is not None and not isinstance(raw_k, bool):
                    try:
                        kv = int(round(float(raw_k)))
                        if 1500 <= kv <= 12000:
                            color_temp_kelvin = kv
                            if not scm:
                                supports_color_temp = True
                    except (TypeError, ValueError):
                        pass
                elif attrs.get("color_temp") is not None and not isinstance(attrs.get("color_temp"), bool):
                    try:
                        mired = float(attrs["color_temp"])
                        if 50.0 <= mired <= 1000.0:
                            color_temp_kelvin = max(1500, min(12000, int(round(1000000.0 / mired))))
                            if not scm:
                                supports_color_temp = True
                    except (TypeError, ValueError):
                        pass

                raw_min_k = attrs.get("min_color_temp_kelvin")
                raw_max_k = attrs.get("max_color_temp_kelvin")
                if raw_min_k is not None and not isinstance(raw_min_k, bool):
                    try:
                        min_kelvin = max(1500, min(10000, int(round(float(raw_min_k)))))
                    except (TypeError, ValueError):
                        pass
                elif attrs.get("max_mireds") is not None and not isinstance(attrs.get("max_mireds"), bool):
                    try:
                        mm = float(attrs["max_mireds"])
                        if 50.0 <= mm <= 1000.0:
                            min_kelvin = max(1500, min(10000, int(round(1000000.0 / mm))))
                    except (TypeError, ValueError):
                        pass
                if raw_max_k is not None and not isinstance(raw_max_k, bool):
                    try:
                        max_kelvin = max(min_kelvin, min(12000, int(round(float(raw_max_k)))))
                    except (TypeError, ValueError):
                        pass
                elif attrs.get("min_mireds") is not None and not isinstance(attrs.get("min_mireds"), bool):
                    try:
                        mn = float(attrs["min_mireds"])
                        if 50.0 <= mn <= 1000.0:
                            max_kelvin = max(min_kelvin, min(12000, int(round(1000000.0 / mn))))
                    except (TypeError, ValueError):
                        pass

                raw_effs = attrs.get("effect_list")
                if isinstance(raw_effs, list):
                    seen_eff: set[str] = set()
                    for ef in raw_effs:
                        cleaned_ef = clean_text(ef, 36)
                        if cleaned_ef and cleaned_ef not in seen_eff:
                            seen_eff.add(cleaned_ef)
                            effects.append(cleaned_ef)
                        if len(effects) >= 24:
                            break
                cur_effect = clean_text(attrs.get("effect") or "", 36)

                members = attrs.get("entity_id")
                if isinstance(members, list) and len(members) > 0:
                    is_group = True
                    member_count = len(members)
                    for mid in members[:32]:
                        ms = str(mid or "").strip()
                        if ENTITY_ID_RE.match(ms):
                            member_ids.append(ms)
            devices.append({
                "entityId": eid,
                "domain": domain,
                "name": name,
                "state": state_val.lower(),
                "isOn": is_on,
                "dimmable": dimmable,
                "brightnessPct": brightness_pct,
                "supportsColor": supports_color,
                "supportsColorTemp": supports_color_temp,
                "rgbHex": rgb_hex,
                "colorTempKelvin": color_temp_kelvin,
                "minKelvin": min_kelvin,
                "maxKelvin": max_kelvin,
                "effects": effects,
                "effect": cur_effect,
                "isGroup": is_group,
                "memberCount": member_count,
                "memberIds": member_ids,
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
            raw_targets = attrs.get("entity_id")
            target_ids: list[str] = []
            target_count = 0
            targets_truncated = False
            if isinstance(raw_targets, list):
                target_count = len(raw_targets)
                if target_count > 32:
                    targets_truncated = True
                for tid in raw_targets[:32]:
                    ts = str(tid or "").strip()
                    if ENTITY_ID_RE.match(ts):
                        target_ids.append(ts)
                    else:
                        targets_truncated = True
            scenes.append({
                "entityId": eid,
                "domain": domain,
                "name": name,
                "groupName": clean_text(attrs.get("group_name") or "", 36),
                "targetEntityIds": target_ids,
                "targetCount": target_count,
                "targetsTruncated": targets_truncated,
            })

    dom_ord = {"light": 0, "switch": 1, "input_boolean": 2, "fan": 3, "lock": 4, "cover": 5}
    devices.sort(key=lambda d: (0 if d["isOn"] else 1, dom_ord.get(d["domain"], 9), 0 if d.get("isGroup") else 1, d["name"].lower()))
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
    pgid = proc.pid
    if pgid and pgid > 0:
        try:
            os.killpg(pgid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass
    else:
        try:
            proc.kill()
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _run_bounded_status(argv: list[str], timeout: float = 2.0, max_bytes: int = 262144) -> tuple[int, str]:
    try:
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return 127, ""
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
                return 124, ""
            events = sel.select(timeout=min(0.15, rem))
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
                    return 122, ""
                chunks.append(part)
                total += len(part)
        try:
            rc = proc.wait(timeout=max(0.2, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            _terminate_and_reap(proc)
            return 124, ""
        return int(rc), b"".join(chunks).decode("utf-8", errors="replace")
    finally:
        sel.close()
        try:
            proc.stdout.close()
        except OSError:
            pass
        if proc.poll() is None:
            _terminate_and_reap(proc)


def _run_bounded(argv: list[str], timeout: float = 2.0, max_bytes: int = 262144) -> str:
    rc, out = _run_bounded_status(argv, timeout=timeout, max_bytes=max_bytes)
    return out if rc == 0 else ""


def cmd_read_token_clipboard(
    argv_override: list[str] | None = None,
    timeout: float = 1.5,
    max_bytes: int = 1024,
) -> dict[str, Any]:
    if argv_override is not None:
        argv = argv_override
    else:
        wl_paste = shutil.which("wl-paste")
        if not wl_paste:
            return {"ok": False, "error": "wl-paste is not installed."}
        argv = [wl_paste, "--no-newline", "--type", "text/plain"]
    rc, out = _run_bounded_status(argv, timeout=timeout, max_bytes=max_bytes)
    if rc == 124:
        return {"ok": False, "error": "Clipboard read timed out."}
    if rc == 122:
        return {"ok": False, "error": "Clipboard content exceeds Home Assistant token size limit."}
    if rc != 0:
        return {"ok": False, "error": "Clipboard is empty or unreadable."}
    tok = out.strip()
    if not is_valid_token(tok):
        return {"ok": False, "error": "Clipboard does not contain a valid Home Assistant Long-Lived Access Token."}
    return {"ok": True, "token": tok}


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


def cmd_snapshot(
    creds_path: str = CREDS_PATH,
    ca_path: str = CA_PATH,
    expected_instance: str = "",
    expected_url: str = "",
) -> dict[str, Any]:
    store, warn = _read_store(creds_path)
    if warn == "permissive_remediated":
        return {
            "ok": False,
            "configured": False,
            "connected": False,
            "activeInstanceId": "",
            "activeInstanceName": "",
            "baseUrl": "",
            "instances": [],
            "tlsUntrusted": False,
            "error": "Credentials permissions were tightened to 0600; please re-connect your Home Assistant instance.",
            "devices": [], "thermostats": [], "sensors": [], "scenes": [],
            "summary": {"lightsOn": 0, "lightsTotal": 0, "devicesTotal": 0, "sensorsTotal": 0, "scenesTotal": 0},
        }
    creds = _active_instance(store)
    pub_instances = _public_instances(store)
    if not creds:
        return {
            "ok": True,
            "configured": False,
            "connected": False,
            "activeInstanceId": "",
            "activeInstanceName": "",
            "baseUrl": "",
            "instances": [],
            "tlsUntrusted": False,
            "error": "",
            "devices": [],
            "thermostats": [],
            "sensors": [],
            "scenes": [],
            "summary": {"lightsOn": 0, "lightsTotal": 0, "devicesTotal": 0, "sensorsTotal": 0, "scenesTotal": 0},
        }

    exp_id = str(expected_instance or "").strip().lower()
    if exp_id and exp_id != creds["id"]:
        return {
            "ok": False,
            "configured": True,
            "connected": False,
            "staleOrigin": True,
            "activeInstanceId": creds["id"],
            "activeInstanceName": creds["name"],
            "baseUrl": creds["baseUrl"],
            "instances": pub_instances,
            "error": "Active Home Assistant instance changed.",
        }
    if expected_url:
        es, eh, ep, eerr = parse_ha_url(expected_url)
        if eerr or _origin_tuple(es, eh, ep) != _origin_tuple(creds["scheme"], creds["host"], creds["port"]):
            return {
                "ok": False,
                "configured": True,
                "connected": False,
                "staleOrigin": True,
                "activeInstanceId": creds["id"],
                "activeInstanceName": creds["name"],
                "baseUrl": creds["baseUrl"],
                "instances": pub_instances,
                "error": "Active Home Assistant server changed.",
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
            "activeInstanceId": creds["id"],
            "activeInstanceName": creds["name"],
            "baseUrl": creds["baseUrl"],
            "instances": pub_instances,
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
            "activeInstanceId": creds["id"],
            "activeInstanceName": creds["name"],
            "baseUrl": creds["baseUrl"],
            "instances": pub_instances,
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
        "activeInstanceId": creds["id"],
        "activeInstanceName": creds["name"],
        "baseUrl": creds["baseUrl"],
        "instances": pub_instances,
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

    req_id = str(payload.get("id") or "").strip().lower()
    add_new = bool(payload.get("addNew"))
    raw_name = clean_text(payload.get("name") or "", 28)
    raw_tok = str(payload.get("token") or "").strip()
    raw_pin = normalize_fingerprint(payload.get("pinFingerprint") or "")

    # Phase 1: snapshot store & validate credentials atomically under exclusive lock.
    try:
        with _store_lock(creds_path):
            pre_state = _store_state_token(creds_path)
            store, warn = _read_store(creds_path)
            if warn == "permissive_remediated" or store is None:
                store = {"version": 2, "activeId": "", "instances": []}

            instances: list[dict[str, Any]] = list(store.get("instances") or [])
            target: dict[str, Any] | None = None
            target_idx = -1
            if req_id and INSTANCE_ID_RE.match(req_id):
                for i, inst in enumerate(instances):
                    if inst["id"] == req_id:
                        target = inst
                        target_idx = i
                        break

            raw_url = str(payload.get("url") or (target["baseUrl"] if target else "") or "").strip()
            scheme, host, port, uerr = parse_ha_url(raw_url)
            if uerr:
                return {"ok": False, "error": uerr}
            new_origin = _origin_tuple(scheme, host, port)

            if target is None and not add_new:
                for i, inst in enumerate(instances):
                    if _origin_tuple(inst["scheme"], inst["host"], inst["port"]) == new_origin:
                        target = inst
                        target_idx = i
                        break

            if target is None and len(instances) >= MAX_INSTANCES:
                return {"ok": False, "error": f"Maximum of {MAX_INSTANCES} Home Assistant instances reached."}

            same_origin = bool(
                target is not None
                and _origin_tuple(target["scheme"], target["host"], target["port"]) == new_origin
            )
            if raw_tok:
                tok = raw_tok
            elif same_origin and target is not None:
                tok = str(target["token"] or "").strip()
            else:
                return {
                    "ok": False,
                    "error": "Enter a fresh Long-Lived Access Token when configuring a different Home Assistant server origin.",
                }
            if not is_valid_token(tok):
                return {"ok": False, "error": "Enter a valid Home Assistant Long-Lived Access Token."}

            pin = raw_pin
            if not pin and same_origin and target is not None:
                pin = target.get("pinnedFingerprint", "")

            base_url = format_base_url(scheme, host, port)
            existing_ids = {inst["id"] for inst in instances}
            inst_name = raw_name or (target["name"] if target else _default_instance_name(host))
            inst_id = target["id"] if target is not None else _make_instance_id(inst_name, host, existing_ids)

            # Pure rename on an existing saved instance (identical origin, unchanged token/pin):
            # commit immediately under lock without requiring the remote server to be online.
            if (
                target is not None
                and req_id
                and same_origin
                and not raw_tok
                and not raw_pin
                and raw_name
                and raw_name != target["name"]
            ):
                renamed = dict(target)
                renamed["name"] = inst_name
                instances[target_idx] = renamed
                kept_active = str(store.get("activeId") or inst_id)
                new_store = {"version": 2, "activeId": kept_active, "instances": instances}
                _write_store(new_store, creds_path)
                act = _active_instance(new_store) or renamed
                return {
                    "ok": True,
                    "configured": True,
                    "renamedOnly": True,
                    "savedName": inst_name,
                    "activeInstanceId": act["id"],
                    "activeInstanceName": act["name"],
                    "baseUrl": act["baseUrl"],
                    "instances": _public_instances(new_store),
                }
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}

    # Phase 2: verify connectivity / TLS pin outside the file lock so concurrent disconnects aren't blocked.
    status, _data, err, untrusted = ha_request(scheme, host, port, tok, "GET", "/api/", None, pin, ca_path, timeout=5.5)
    if untrusted:
        cert = inspect_peer_certificate(host, port, timeout=3.5)
        return {
            "ok": False,
            "tlsUntrusted": True,
            "instanceId": target["id"] if target else "",
            "baseUrl": base_url,
            "fingerprintHex": cert.get("fingerprintHex", ""),
            "fingerprint": cert.get("fingerprint", ""),
            "error": "Self-signed HTTPS certificate detected. Verify SHA-256 and click Trust & Pin.",
        }
    if err or status != 200:
        return {"ok": False, "error": err or f"Could not connect to Home Assistant ({status})."}

    # Phase 3: re-acquire lock and verify source store did NOT change (e.g. Disconnect/Remove) while connecting!
    rec = {
        "id": inst_id,
        "name": inst_name,
        "scheme": scheme,
        "host": host,
        "port": port,
        "baseUrl": base_url,
        "token": tok,
        "pinnedFingerprint": pin,
    }
    try:
        with _store_lock(creds_path):
            post_state = _store_state_token(creds_path)
            if post_state != pre_state:
                return {
                    "ok": False,
                    "staleStore": True,
                    "error": "Saved Home Assistant credentials changed while connecting; please try again.",
                }
            if target_idx >= 0:
                instances[target_idx] = rec
            else:
                instances.append(rec)
            new_store = {"version": 2, "activeId": inst_id, "instances": instances}
            _write_store(new_store, creds_path)
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}
    return {
        "ok": True,
        "configured": True,
        "savedName": inst_name,
        "activeInstanceId": inst_id,
        "activeInstanceName": inst_name,
        "baseUrl": base_url,
        "instances": _public_instances(new_store),
    }


def cmd_select_instance(instance_id: str, creds_path: str = CREDS_PATH) -> dict[str, Any]:
    iid = str(instance_id or "").strip().lower()
    if not INSTANCE_ID_RE.match(iid):
        return {"ok": False, "error": "Invalid Home Assistant instance ID."}
    try:
        with _store_lock(creds_path):
            store, warn = _read_store(creds_path)
            if warn == "permissive_remediated" or not store:
                return {"ok": False, "error": "No Home Assistant instances configured."}
            found = next((inst for inst in store["instances"] if inst["id"] == iid), None)
            if not found:
                return {"ok": False, "error": "Selected Home Assistant instance was not found."}
            store["activeId"] = iid
            _write_store(store, creds_path)
            return {
                "ok": True,
                "configured": True,
                "activeInstanceId": found["id"],
                "activeInstanceName": found["name"],
                "baseUrl": found["baseUrl"],
                "instances": _public_instances(store),
            }
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}


def cmd_remove_instance(instance_id: str, creds_path: str = CREDS_PATH) -> dict[str, Any]:
    iid = str(instance_id or "").strip().lower()
    if not INSTANCE_ID_RE.match(iid):
        return {"ok": False, "error": "Invalid Home Assistant instance ID."}
    try:
        with _store_lock(creds_path):
            store, warn = _read_store(creds_path)
            if warn == "permissive_remediated" or not store:
                return {"ok": False, "error": "No Home Assistant instances configured."}
            remaining = [inst for inst in store["instances"] if inst["id"] != iid]
            if len(remaining) == len(store["instances"]):
                return {"ok": False, "error": "Home Assistant instance not found."}
            if not remaining:
                return _unlink_creds_unlocked(creds_path)
            next_active = store["activeId"] if any(i["id"] == store["activeId"] for i in remaining) else remaining[0]["id"]
            new_store = {"version": 2, "activeId": next_active, "instances": remaining}
            _write_store(new_store, creds_path)
            act = _active_instance(new_store)
            assert act is not None
            return {
                "ok": True,
                "configured": True,
                "activeInstanceId": act["id"],
                "activeInstanceName": act["name"],
                "baseUrl": act["baseUrl"],
                "instances": _public_instances(new_store),
            }
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}


def cmd_clear_config(creds_path: str = CREDS_PATH) -> dict[str, Any]:
    parent = os.path.dirname(creds_path) or "."
    if not os.path.exists(parent):
        return {"ok": True, "configured": False, "activeInstanceId": "", "activeInstanceName": "", "baseUrl": "", "instances": []}
    try:
        with _store_lock(creds_path):
            return _unlink_creds_unlocked(creds_path)
    except OSError as exc:
        return {"ok": False, "configured": os.path.exists(creds_path), "error": clean_text(str(exc), 120)}


def cmd_call_service(raw_stdin: str, creds_path: str = CREDS_PATH, ca_path: str = CA_PATH) -> dict[str, Any]:
    try:
        payload = json.loads(raw_stdin or "{}")
    except ValueError:
        return {"ok": False, "error": "Invalid JSON payload."}
    if not isinstance(payload, dict):
        return {"ok": False, "error": "Invalid service payload."}
    if payload.get("readOnly") is True:
        return {"ok": False, "error": "Read-only mode is enabled."}

    domain = str(payload.get("domain") or "").strip().lower()
    service = str(payload.get("service") or "").strip().lower()
    if domain not in ALLOWED_SERVICES or service not in ALLOWED_SERVICES[domain]:
        return {"ok": False, "error": "Service not permitted."}

    raw_ids = payload.get("entityIds")
    has_light_attr = any(
        payload.get(k) is not None
        for k in ("brightnessPct", "rgbColor", "colorTempKelvin", "effect")
    )
    entity_target: Any
    if isinstance(raw_ids, list):
        if not (domain == "light" and service == "turn_on" and has_light_attr):
            return {"ok": False, "error": "Bulk entityIds is only permitted for light.turn_on brightness, color, temperature, or effect updates."}
        valid_ids: list[str] = []
        seen_ids: set[str] = set()
        for item in raw_ids[:MAX_DEVICES]:
            cid = str(item or "").strip()
            if not ENTITY_ID_RE.match(cid) or not cid.startswith("light."):
                return {"ok": False, "error": "Invalid light entity ID in batch."}
            if cid not in seen_ids:
                seen_ids.add(cid)
                valid_ids.append(cid)
        if not valid_ids:
            return {"ok": False, "error": "No valid light entity IDs provided."}
        entity_target = valid_ids
        entity_id = valid_ids[0]
    else:
        entity_id = str(payload.get("entityId") or "").strip()
        if entity_id == "all":
            if not (domain == "light" and service == "turn_off"):
                return {"ok": False, "error": "Bulk 'all' target is only permitted for light.turn_off."}
        else:
            if not ENTITY_ID_RE.match(entity_id):
                return {"ok": False, "error": "Invalid entity ID."}
            if entity_id.split(".", 1)[0] != domain:
                return {"ok": False, "error": "Entity domain mismatch."}
        entity_target = entity_id

    exp_id = str(payload.get("expectedInstanceId") or "").strip().lower()
    exp_url = str(payload.get("expectedBaseUrl") or "").strip()
    es, eh, ep, eerr = parse_ha_url(exp_url)
    if not INSTANCE_ID_RE.match(exp_id) or eerr:
        return {"ok": False, "error": "Displayed Home Assistant instance context is required before running a service."}

    store, warn = _read_store(creds_path)
    creds = _active_instance(store) if warn == "" else None
    if not creds:
        return {"ok": False, "error": "Home Assistant is not configured."}
    if creds["id"] != exp_id or _origin_tuple(es, eh, ep) != _origin_tuple(creds["scheme"], creds["host"], creds["port"]):
        return {
            "ok": False,
            "staleOrigin": True,
            "error": "Active Home Assistant instance changed before action ran; refresh and try again.",
        }

    body: dict[str, Any] = {"entity_id": entity_target}
    if domain == "light" and service == "turn_on":
        if payload.get("rgbColor") is not None and payload.get("colorTempKelvin") is not None:
            return {"ok": False, "error": "Specify either RGB color or color temperature, not both."}
        if payload.get("brightnessPct") is not None:
            raw_bp = payload["brightnessPct"]
            if isinstance(raw_bp, bool):
                return {"ok": False, "error": "Invalid brightness percentage."}
            try:
                bp = max(1, min(100, int(raw_bp)))
                body["brightness_pct"] = bp
            except (TypeError, ValueError):
                return {"ok": False, "error": "Invalid brightness percentage."}
        if payload.get("rgbColor") is not None:
            raw_rgb = payload["rgbColor"]
            if not isinstance(raw_rgb, list) or len(raw_rgb) != 3 or any(isinstance(c, bool) for c in raw_rgb):
                return {"ok": False, "error": "Invalid RGB color triplet."}
            try:
                rgb_vals = [int(c) for c in raw_rgb]
            except (TypeError, ValueError):
                return {"ok": False, "error": "Invalid RGB color triplet."}
            if any(c < 0 or c > 255 for c in rgb_vals):
                return {"ok": False, "error": "RGB channels must be between 0 and 255."}
            body["rgb_color"] = rgb_vals
        if payload.get("colorTempKelvin") is not None:
            raw_k = payload["colorTempKelvin"]
            if isinstance(raw_k, bool):
                return {"ok": False, "error": "Invalid color temperature."}
            try:
                kv = int(round(float(raw_k)))
            except (TypeError, ValueError):
                return {"ok": False, "error": "Invalid color temperature."}
            if not (1500 <= kv <= 12000):
                return {"ok": False, "error": "Color temperature must be between 1500K and 12000K."}
            body["color_temp_kelvin"] = kv
        if payload.get("effect") is not None:
            raw_eff = payload["effect"]
            if not isinstance(raw_eff, str):
                return {"ok": False, "error": "Invalid light effect name."}
            eff = raw_eff.strip()
            if not eff or len(eff) > EFFECT_MAX_LEN or any(ord(ch) < 32 or ord(ch) == 127 for ch in eff):
                return {"ok": False, "error": "Invalid light effect name."}
            body["effect"] = eff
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
    return {"ok": True, "entityId": entity_id, "service": service, "instanceId": creds["id"]}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="home_helper.py", add_help=False)
    sub = parser.add_subparsers(dest="cmd")
    p_snap = sub.add_parser("snapshot")
    p_snap.add_argument("--expected-instance", default="")
    p_snap.add_argument("--expected-url", default="")
    sub.add_parser("discover")
    sub.add_parser("save-config")
    p_sel = sub.add_parser("select-instance")
    p_sel.add_argument("--id", required=True)
    p_rem = sub.add_parser("remove-instance")
    p_rem.add_argument("--id", required=True)
    sub.add_parser("clear-config")
    sub.add_parser("call-service")
    sub.add_parser("read-token-clipboard")

    try:
        ns = parser.parse_args(argv)
    except SystemExit:
        print(json.dumps({"ok": False, "error": "Invalid arguments."}))
        return 1

    if ns.cmd == "snapshot":
        res = cmd_snapshot(expected_instance=ns.expected_instance, expected_url=ns.expected_url)
    elif ns.cmd == "discover":
        res = cmd_discover()
    elif ns.cmd == "save-config":
        res = cmd_save_config(sys.stdin.read(8192))
    elif ns.cmd == "select-instance":
        res = cmd_select_instance(ns.id)
    elif ns.cmd == "remove-instance":
        res = cmd_remove_instance(ns.id)
    elif ns.cmd == "clear-config":
        res = cmd_clear_config()
    elif ns.cmd == "call-service":
        res = cmd_call_service(sys.stdin.read(16384))
    elif ns.cmd == "read-token-clipboard":
        res = cmd_read_token_clipboard()
    else:
        res = {"ok": False, "error": "Unknown command."}

    print(json.dumps(res, ensure_ascii=False))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
