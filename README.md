# HomeLens — Native Home Assistant Cockpit for Omarchy

![HomeLens Preview](preview.png)

A fast, native **Home Assistant** bar widget and 4-tab keyboard cockpit for `omarchy-shell` — toggle lights with inline brightness stepping, trigger scenes and scripts, inspect thermostats and live sensors, and connect in seconds with guided in-panel setup.

## Features

- **Multi-Instance Support & 1-Click Switcher** — save multiple Home Assistant servers (e.g. *Home*, *Office*, *Cabin*) with independent URLs, Long-Lived Access Tokens, TOFU TLS pins, and per-instance Favorites; switch between them in 1 click from the popup switcher bar or connection settings drawer.
- **Compact Bar Indicator** — crisp custom house-node icon that adapts to your active Omarchy theme: monochrome when idle, accent-colored while lights are on, and amber if Home Assistant is unreachable (optional lit-lights counter available in settings).
- **Favorites Deck** — pin your daily lights, switches, guarded locks, and scenes to the top tab with 1-click toggles, inline brightness bars (`25% / 50% / 75% / 100%`), and an expandable **Color & Mood** tray (RGB presets, full-spectrum hue bar, white color temperature presets, 1-click lighting moods, smart-routed light effects, and strictly target-scoped Home Assistant light scenes).
- **Searchable Devices, Group Dimming, Colors & Moods (`v1.2.0`)** — filter across Lights, Switches, Fans, Locks, and Covers; dim, color, and apply 1-click **Moods** (*Relax*, *Movie*, *Focus*, *Sunset*, *Candle*, *Energize*) to any light or Light Group with live RGB/Kelvin tinting, clickable hue spectrum, white temperatures (`2200K`–`6000K`), smart mixed-group effect routing (`effect_list`), and target-scoped HA scenes; dim or recolor all currently-on lights together via the **Active Lights** master bar; and rely on a 2-click confirmation guard for Locks, Covers, and **All Lights Off**.
- **Climate & Sensors** — adjust thermostat setpoints (`−0.5°` / `+0.5°`) and monitor live temperature, humidity, power, energy, battery, door, and motion sensors at a glance.
- **Searchable Scenes & Scripts** — filter and scroll up to 60 Home Assistant scenes (with room/group labels) and scripts in one click, or middle-click the bar icon to open your Home Assistant web dashboard directly.
- **Zero-Terminal Onboarding** — includes optional on-demand local mDNS/LAN discovery (`:8123`), step-by-step Long-Lived Access Token instructions, bounded clipboard token paste (`wl-paste`, 1024-byte cap, 1.5s deadline), and explicit SHA-256 TOFU TLS certificate pinning per instance.
- **Keyboard-First & Multilingual** — native Wayland `KeyboardPanel` (`1`–`4` tabs, `/` search, `R` refresh, `Esc` close) with 7 built-in languages (`en`, `da`, `de`, `es`, `fr`, `ja`, `pt-BR`).

## Requirements

- **Omarchy** (`omarchy-shell`)
- **Python 3** (standard library only — zero external packages)
- A reachable **Home Assistant** instance and a **Long-Lived Access Token**
- Optional: `wl-paste` (1-click token paste button), `avahi-browse` / `ip` (on-demand LAN discovery)

## Installation

Install directly from the Omarchy Plugin Marketplace or via the CLI:

```bash
omarchy plugin install https://github.com/yanntalhouarne/omarchy-home-lens
```

Then enable **HomeLens** in your Omarchy bar settings, click the bar icon, and paste your Home Assistant URL and Long-Lived Access Token.

## Removal

```bash
omarchy plugin remove io.github.yanntalhouarne.home-lens
```

Optional cleanup of stored Home Assistant credentials:

```bash
rm -rf ~/.config/omarchy/home-lens
```

## Security & Privacy

- **Strict TLS & private-LAN HTTP guard** — public hostnames strictly require `https://`; plaintext `http://` is permitted only for private LAN/VPN/loopback addresses. Self-signed HTTPS certificates are verified by explicit SHA-256 fingerprint pinning (or custom `~/.config/omarchy/home-lens/ca.pem`).
- **No-redirect authenticated requests & hard deadlines** — `http.client` refuses HTTP redirects so your Bearer token is never forwarded across origins, and every request enforces a total monotonic wall-clock deadline and response byte cap.
- **Private `0600` multi-instance credential storage** — tokens are passed strictly via `stdin` (never process `argv`), stored atomically via `tempfile.mkstemp` in `~/.config/omarchy/home-lens/credentials.json` (`0600`), opened with `O_NOFOLLOW | O_NONBLOCK` + uid/mode verification, and legacy single-instance files auto-migrate seamlessly.
- **Origin- & instance-bound actions** — switching instances cancels in-flight refreshes and drops stale snapshots via epoch + origin checks; every service call and 2-click lock/cover/all-lights-off confirmation is bound strictly to the displayed instance ID and server origin so an action can never fire on another Home Assistant instance.
- **Bounded clipboard paste** — paste shortcuts (`Ctrl+V`, `Shift+Insert`, middle-click) and the `Paste` button on the token input route through a bounded helper (`wl-paste`, 1024-byte cap, 1.5s deadline, token format check).
- **Allow-listed smart-home services** — only safe smart-home domains (`light`, `switch`, `input_boolean`, `fan`, `lock`, `cover`, `climate`, `scene`, `script`) are callable; Locks, Covers, and All Lights Off require explicit 2-click confirmation, and an optional Read-Only UI mode is enforced in both UI and helper.

## License

MIT — see [LICENSE](LICENSE).
