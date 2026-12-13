.pragma library

var ENTITY_RE = /^[a-z][a-z0-9_]{0,31}\.[a-z0-9_]{1,96}$/
var INSTANCE_ID_RE = /^[a-z0-9][a-z0-9-]{0,31}$/
var BASE_URL_RE = /^https?:\/\/[A-Za-z0-9][A-Za-z0-9._-]{0,127}(?::\d{1,5})?$/

function isList(v) {
  return Array.isArray(v) || Boolean(v && typeof v === "object" && typeof v.length === "number")
}

function toArray(v) {
  if (!isList(v)) return []
  var out = []
  for (var i = 0; i < v.length; i++) out.push(v[i])
  return out
}

function truncateText(raw, maxLen) {
  var limit = maxLen > 0 ? maxLen : 120
  var s = String(raw === undefined || raw === null ? "" : raw)
    .replace(/[\x00-\x1f\x7f]+/g, " ")
    .trim()
  if (s.length <= limit) return s
  return s.slice(0, Math.max(1, limit - 1)) + "…"
}

function neutralizeMarkup(raw, maxLen) {
  var clean = truncateText(raw, maxLen || 160)
  return clean
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;")
}

function mergeInlineSettings(current, patch) {
  var out = {}
  if (current && typeof current === "object") {
    var keys = Object.keys(current)
    for (var i = 0; i < keys.length; i++) out[keys[i]] = current[keys[i]]
  }
  if (patch && typeof patch === "object") {
    var pkeys = Object.keys(patch)
    for (var j = 0; j < pkeys.length; j++) out[pkeys[j]] = patch[pkeys[j]]
  }
  return out
}

function sanitizeBaseUrl(raw) {
  var s = String(raw || "").trim().replace(/\/+$/, "")
  return BASE_URL_RE.test(s) ? s : ""
}

function normalizeOriginKey(raw) {
  var s = sanitizeBaseUrl(raw)
  var m = /^(https?):\/\/([A-Za-z0-9][A-Za-z0-9._-]{0,127})(?::(\d{1,5}))?$/.exec(s)
  if (!m) return ""
  var scheme = m[1].toLowerCase()
  var host = m[2].toLowerCase()
  var port = m[3] ? Number(m[3]) : (scheme === "https" ? 443 : 80)
  if (!(port >= 1 && port <= 65535)) return ""
  return scheme + "://" + host + ":" + port
}

function buildHaWebUrl(baseUrl, pathSuffix) {
  var base = sanitizeBaseUrl(baseUrl)
  if (!base) return ""
  var suffix = String(pathSuffix || "/").trim()
  if (suffix.charAt(0) !== "/") suffix = "/" + suffix
  return base + suffix
}

function parseFavoritesList(csv) {
  var out = []
  var seen = {}
  var parts = String(csv || "").split(",")
  for (var i = 0; i < parts.length; i++) {
    var id = parts[i].trim()
    if (ENTITY_RE.test(id) && !seen[id]) {
      seen[id] = true
      out.push(id)
    }
  }
  return out
}

function toggleFavoriteCsv(csv, entityId) {
  var id = String(entityId || "").trim()
  if (!ENTITY_RE.test(id)) return String(csv || "")
  var list = parseFavoritesList(csv)
  var idx = list.indexOf(id)
  if (idx >= 0) list.splice(idx, 1)
  else list.push(id)
  return list.join(",")
}

function isFavorite(csv, entityId) {
  return parseFavoritesList(csv).indexOf(String(entityId || "").trim()) >= 0
}

function _parseFavoritesMap(rawSetting) {
  var s = String(rawSetting || "").trim()
  var map = {}
  if (!s) return map
  if (s.indexOf("=") === -1) {
    var legacy = parseFavoritesList(s)
    if (legacy.length > 0) map["default"] = legacy
    return map
  }
  var groups = s.split(";")
  for (var i = 0; i < groups.length; i++) {
    var g = groups[i].trim()
    if (!g) continue
    var eq = g.indexOf("=")
    if (eq <= 0) continue
    var iid = g.slice(0, eq).trim().toLowerCase()
    if (!INSTANCE_ID_RE.test(iid)) continue
    var list = parseFavoritesList(g.slice(eq + 1))
    if (list.length > 0) map[iid] = list
  }
  return map
}

function _serializeFavoritesMap(map) {
  var keys = Object.keys(map).sort()
  var parts = []
  for (var i = 0; i < keys.length; i++) {
    var k = keys[i]
    var arr = map[k]
    if (INSTANCE_ID_RE.test(k) && arr && arr.length > 0) {
      parts.push(k + "=" + arr.join(","))
    }
  }
  return parts.join(";")
}

function favoritesCsvForInstance(rawSetting, instanceId) {
  var iid = String(instanceId || "default").trim().toLowerCase() || "default"
  var map = _parseFavoritesMap(rawSetting)
  return (map[iid] || []).join(",")
}

function toggleFavoriteForInstance(rawSetting, instanceId, entityId) {
  var id = String(entityId || "").trim()
  if (!ENTITY_RE.test(id)) return String(rawSetting || "")
  var iid = String(instanceId || "default").trim().toLowerCase()
  if (!INSTANCE_ID_RE.test(iid)) iid = "default"
  var map = _parseFavoritesMap(rawSetting)
  var list = (map[iid] || []).slice()
  var idx = list.indexOf(id)
  if (idx >= 0) list.splice(idx, 1)
  else list.push(id)
  if (list.length > 0) map[iid] = list
  else delete map[iid]
  return _serializeFavoritesMap(map)
}

function filterDevices(devices, query, domainFilter) {
  var list = toArray(devices)
  var q = String(query || "").trim().toLowerCase()
  var df = String(domainFilter || "all")
  var out = []
  for (var i = 0; i < list.length; i++) {
    var d = list[i]
    if (!d) continue
    if (df === "on" && !d.isOn) continue
    if (df === "lights" && d.domain !== "light") continue
    if (df === "switches" && d.domain !== "switch" && d.domain !== "input_boolean") continue
    if (df === "other" && (d.domain === "light" || d.domain === "switch" || d.domain === "input_boolean")) continue
    if (q) {
      var hay = (String(d.name || "") + " " + String(d.entityId || "") + " " + String(d.domain || "")).toLowerCase()
      if (hay.indexOf(q) === -1) continue
    }
    out.push(d)
  }
  return out
}

function collectFavorites(devices, scenes, sensors, favCsv) {
  var favIds = parseFavoritesList(favCsv)
  if (favIds.length === 0) return []
  var byId = {}
  var ds = toArray(devices)
  var scs = toArray(scenes)
  var sns = toArray(sensors)
  for (var i = 0; i < ds.length; i++) if (ds[i]) byId[ds[i].entityId] = ds[i]
  for (var j = 0; j < scs.length; j++) if (scs[j]) byId[scs[j].entityId] = scs[j]
  for (var k = 0; k < sns.length; k++) if (sns[k]) byId[sns[k].entityId] = sns[k]
  var out = []
  for (var f = 0; f < favIds.length; f++) {
    if (byId[favIds[f]]) out.push(byId[favIds[f]])
  }
  return out
}

function activeDimmableLightIds(devices) {
  var ds = toArray(devices)
  var leaves = []
  var groups = []
  for (var i = 0; i < ds.length; i++) {
    var d = ds[i]
    if (!d || d.domain !== "light" || !d.isOn || !d.dimmable || !ENTITY_RE.test(String(d.entityId || ""))) continue
    if (d.isGroup) groups.push(d.entityId)
    else leaves.push(d.entityId)
  }
  return leaves.length > 0 ? leaves : groups
}

function averageActiveBrightness(devices) {
  var ds = toArray(devices)
  var leafSum = 0
  var leafCnt = 0
  var grpSum = 0
  var grpCnt = 0
  for (var i = 0; i < ds.length; i++) {
    var d = ds[i]
    if (!d || d.domain !== "light" || !d.isOn || !d.dimmable) continue
    var pct = Math.max(0, Math.min(100, Number(d.brightnessPct) || 0))
    if (d.isGroup) { grpSum += pct; grpCnt++ }
    else { leafSum += pct; leafCnt++ }
  }
  if (leafCnt > 0) return Math.round(leafSum / leafCnt)
  if (grpCnt > 0) return Math.round(grpSum / grpCnt)
  return 0
}

function domainGlyph(domain, deviceClass) {
  if (domain === "light") return "󰌵"
  if (domain === "switch" || domain === "input_boolean") return "󰔡"
  if (domain === "fan") return "󰈐"
  if (domain === "lock") return "󰌾"
  if (domain === "cover") return "󰊛"
  if (domain === "climate") return "󰔏"
  if (domain === "scene") return "󰁨"
  if (domain === "script") return "󰐊"
  if (deviceClass === "temperature") return "󰔏"
  if (deviceClass === "humidity") return "󰖎"
  if (deviceClass === "power" || deviceClass === "energy") return "󱐋"
  if (deviceClass === "battery") return "󰁹"
  if (deviceClass === "door" || deviceClass === "window") return "󰠚"
  if (deviceClass === "motion" || deviceClass === "occupancy") return "󰍉"
  return "󰋑"
}

function computeHealthState(configured, connected) {
  if (!configured) return "setup"
  if (!connected) return "error"
  return "ok"
}

function _instanceScope(instanceId, baseUrl) {
  var iid = String(instanceId || "").trim().toLowerCase()
  var orig = normalizeOriginKey(baseUrl)
  if (!iid && !orig) return ""
  return iid + "@" + orig + ":"
}

function allLightsOffConfirmKey(instanceId, baseUrl) {
  var iid = String(instanceId || "").trim().toLowerCase()
  var orig = normalizeOriginKey(baseUrl)
  if (!iid || !orig) return ""
  return "allOff:" + iid + "@" + orig
}

function removeInstanceConfirmKey(instanceId) {
  var iid = String(instanceId || "").trim().toLowerCase()
  return INSTANCE_ID_RE.test(iid) ? ("remove:" + iid) : ""
}

function guardedActionForDevice(dev, instanceId, baseUrl) {
  if (!dev || !dev.entityId) return null
  var scope = _instanceScope(instanceId, baseUrl)
  if (dev.domain === "lock") {
    var lsvc = dev.state === "locked" ? "unlock" : "lock"
    return {
      domain: "lock",
      service: lsvc,
      key: "lock:" + scope + dev.entityId + ":" + lsvc,
      labelKey: lsvc === "unlock" ? "action.confirmUnlock" : "action.confirmLock"
    }
  }
  if (dev.domain === "cover") {
    var csvc = dev.isOn ? "close_cover" : "open_cover"
    return {
      domain: "cover",
      service: csvc,
      key: "cover:" + scope + dev.entityId + ":" + csvc,
      labelKey: csvc === "open_cover" ? "action.confirmOpen" : "action.confirmClose"
    }
  }
  return null
}

function resolveArmedAction(armedKey, dev, instanceId, baseUrl) {
  var act = guardedActionForDevice(dev, instanceId, baseUrl)
  if (!act) return { guarded: false, match: false, action: null, nextKey: "" }
  if (String(armedKey || "") === act.key) {
    return { guarded: true, match: true, action: act, nextKey: "" }
  }
  return { guarded: true, match: false, action: act, nextKey: act.key }
}

function isArmedKeyValidForDevices(armedKey, devices, instanceId, baseUrl) {
  var k = String(armedKey || "")
  if (!k || (k.indexOf("lock:") !== 0 && k.indexOf("cover:") !== 0)) return true
  var list = toArray(devices)
  for (var i = 0; i < list.length; i++) {
    var act = guardedActionForDevice(list[i], instanceId, baseUrl)
    if (act && act.key === k) return true
  }
  return false
}

function buildBarTooltip(configured, connected, summary, labels, activeInstanceName) {
  var L = labels || {}
  var s = summary || {}
  var title = String(L.title || "HomeLens")
  if (configured && activeInstanceName) title = title + " · " + String(activeInstanceName)
  var lines = [neutralizeMarkup(title, 64)]
  if (!configured) {
    lines.push(neutralizeMarkup(L.notConfigured || "Click to connect Home Assistant", 120))
  } else if (!connected) {
    lines.push(neutralizeMarkup(L.unreachable || "Home Assistant is unreachable", 120))
  } else {
    lines.push(neutralizeMarkup(
      String(L.lightsOn || "%1 of %2 lights on")
        .replace("%1", String(Number(s.lightsOn) || 0))
        .replace("%2", String(Number(s.lightsTotal) || 0)),
      96
    ))
    lines.push(neutralizeMarkup(
      String(L.devices || "%1 devices · %2 sensors")
        .replace("%1", String(Number(s.devicesTotal) || 0))
        .replace("%2", String(Number(s.sensorsTotal) || 0)),
      96
    ))
  }
  if (L.hint) lines.push(neutralizeMarkup(L.hint, 120))
  return lines.join("\n")
}

function buildDemoState() {
  var devices = [
    { entityId: "light.living_room", domain: "light", name: "Living Room Lights", state: "on", isOn: true, dimmable: true, brightnessPct: 60, isGroup: true, memberCount: 3, guarded: false },
    { entityId: "light.office_desk", domain: "light", name: "Office Desk Lamp", state: "on", isOn: true, dimmable: true, brightnessPct: 80, isGroup: false, memberCount: 0, guarded: false },
    { entityId: "light.kitchen_strip", domain: "light", name: "Kitchen Under-Cabinet", state: "on", isOn: true, dimmable: true, brightnessPct: 45, isGroup: false, memberCount: 0, guarded: false },
    { entityId: "switch.coffee_espresso", domain: "switch", name: "Espresso Machine", state: "on", isOn: true, dimmable: false, brightnessPct: -1, isGroup: false, memberCount: 0, guarded: false },
    { entityId: "light.bedroom_lamp", domain: "light", name: "Bedroom Nightstand", state: "off", isOn: false, dimmable: true, brightnessPct: 0, isGroup: false, memberCount: 0, guarded: false },
    { entityId: "lock.front_door", domain: "lock", name: "Front Door Lock", state: "locked", isOn: false, dimmable: false, brightnessPct: -1, isGroup: false, memberCount: 0, guarded: true }
  ]
  var thermostats = [
    { entityId: "climate.living_room", domain: "climate", name: "Main Floor Thermostat", hvacMode: "heat", currentTemp: 21.4, targetTemp: 22.0, unit: "°C", hvacModes: ["heat", "cool", "off"] }
  ]
  var sensors = [
    { entityId: "sensor.office_temp", domain: "sensor", name: "Office Temp", deviceClass: "temperature", value: "22.1", unit: "°C", active: false },
    { entityId: "sensor.living_humidity", domain: "sensor", name: "Living Humidity", deviceClass: "humidity", value: "46", unit: "%", active: false },
    { entityId: "sensor.rack_power", domain: "sensor", name: "Homelab Rack", deviceClass: "power", value: "142", unit: "W", active: false },
    { entityId: "binary_sensor.front_door", domain: "binary_sensor", name: "Front Door", deviceClass: "door", value: "off", unit: "", active: false }
  ]
  var scenes = [
    { entityId: "scene.focus_work", domain: "scene", name: "Focus Work" },
    { entityId: "scene.movie_night", domain: "scene", name: "Movie Night" },
    { entityId: "scene.goodnight", domain: "scene", name: "Goodnight All Off" },
    { entityId: "script.brew_morning", domain: "script", name: "Morning Warmup" }
  ]
  return {
    configured: true,
    connected: true,
    activeInstanceId: "home",
    activeInstanceName: "Home",
    baseUrl: "https://home.local:8123",
    instances: [
      { id: "home", name: "Home", baseUrl: "https://home.local:8123", active: true },
      { id: "cabin", name: "Cabin", baseUrl: "https://cabin.local:8123", active: false }
    ],
    favoritesCsv: "light.office_desk,light.living_room,switch.coffee_espresso,scene.focus_work,lock.front_door",
    devices: devices,
    thermostats: thermostats,
    sensors: sensors,
    scenes: scenes,
    summary: { lightsOn: 3, lightsTotal: 4, devicesTotal: 6, sensorsTotal: 4, scenesTotal: 4 }
  }
}
