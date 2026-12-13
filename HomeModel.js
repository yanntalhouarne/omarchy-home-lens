.pragma library

var ENTITY_RE = /^[a-z][a-z0-9_]{0,31}\.[a-z0-9_]{1,96}$/
var INSTANCE_ID_RE = /^[a-z0-9][a-z0-9-]{0,31}$/
var BASE_URL_RE = /^https?:\/\/[A-Za-z0-9][A-Za-z0-9._-]{0,127}(?::\d{1,5})?$/
var HEX_COLOR_RE = /^#[0-9a-fA-F]{6}$/

var COLOR_PRESETS = [
  { id: "red",    hex: "#ff3b30", rgb: [255, 59, 48] },
  { id: "orange", hex: "#ff8c00", rgb: [255, 140, 0] },
  { id: "gold",   hex: "#ffd000", rgb: [255, 208, 0] },
  { id: "green",  hex: "#22c55e", rgb: [34, 197, 94] },
  { id: "cyan",   hex: "#06b6d4", rgb: [6, 182, 212] },
  { id: "blue",   hex: "#3b82f6", rgb: [59, 130, 246] },
  { id: "purple", hex: "#8b5cf6", rgb: [139, 92, 246] },
  { id: "pink",   hex: "#ec4899", rgb: [236, 72, 153] }
]

var TEMP_PRESETS = [
  { id: "candle",  kelvin: 2200, hex: "#ff9e44", rgb: [255, 158, 68],  labelKey: "lights.tempCandle" },
  { id: "warm",    kelvin: 2700, hex: "#ffc478", rgb: [255, 196, 120], labelKey: "lights.tempWarm" },
  { id: "neutral", kelvin: 4000, hex: "#fff0d6", rgb: [255, 240, 214], labelKey: "lights.tempNeutral" },
  { id: "cool",    kelvin: 6000, hex: "#d8ebff", rgb: [216, 235, 255], labelKey: "lights.tempCool" }
]

var MOOD_PRESETS = [
  { id: "relax",    kelvin: 2500, rgb: [255, 168, 88],  brightnessPct: 55,  hex: "#ffa858", preferRgb: false, labelKey: "lights.moodRelax" },
  { id: "movie",    kelvin: 2200, rgb: [139, 92, 246],  brightnessPct: 22,  hex: "#8b5cf6", preferRgb: true,  labelKey: "lights.moodMovie" },
  { id: "focus",    kelvin: 5000, rgb: [224, 242, 254], brightnessPct: 100, hex: "#e0f2fe", preferRgb: false, labelKey: "lights.moodFocus" },
  { id: "sunset",   kelvin: 2100, rgb: [255, 107, 53],  brightnessPct: 65,  hex: "#ff6b35", preferRgb: true,  labelKey: "lights.moodSunset" },
  { id: "candle",   kelvin: 2000, rgb: [255, 140, 42],  brightnessPct: 30,  hex: "#ff8c2a", preferRgb: false, labelKey: "lights.moodCandle" },
  { id: "energize", kelvin: 6200, rgb: [56, 189, 248],  brightnessPct: 95,  hex: "#38bdf8", preferRgb: false, labelKey: "lights.moodEnergize" }
]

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

function activeColorLightIds(devices) {
  var ds = toArray(devices)
  var leaves = []
  var groups = []
  for (var i = 0; i < ds.length; i++) {
    var d = ds[i]
    if (!d || d.domain !== "light" || !d.isOn || !d.supportsColor || !ENTITY_RE.test(String(d.entityId || ""))) continue
    if (d.isGroup) groups.push(d.entityId)
    else leaves.push(d.entityId)
  }
  return leaves.length > 0 ? leaves : groups
}

function activeColorTempLightIds(devices) {
  var ds = toArray(devices)
  var leaves = []
  var groups = []
  for (var i = 0; i < ds.length; i++) {
    var d = ds[i]
    if (!d || d.domain !== "light" || !d.isOn || !d.supportsColorTemp || !ENTITY_RE.test(String(d.entityId || ""))) continue
    if (d.isGroup) groups.push(d.entityId)
    else leaves.push(d.entityId)
  }
  return leaves.length > 0 ? leaves : groups
}

function hueFractionToRgb(frac) {
  var f = Math.max(0, Math.min(1, Number(frac) || 0))
  var h = (f * 360.0) % 360.0
  var x = 1.0 - Math.abs(((h / 60.0) % 2.0) - 1.0)
  var r = 0, g = 0, b = 0
  if (h < 60) { r = 1; g = x; b = 0 }
  else if (h < 120) { r = x; g = 1; b = 0 }
  else if (h < 180) { r = 0; g = 1; b = x }
  else if (h < 240) { r = 0; g = x; b = 1 }
  else if (h < 300) { r = x; g = 0; b = 1 }
  else { r = 1; g = 0; b = x }
  return [Math.round(r * 255), Math.round(g * 255), Math.round(b * 255)]
}

function kelvinToPreviewHex(kelvin) {
  var k = Number(kelvin) || 0
  if (k <= 0) return ""
  if (k <= 2400) return "#ff9e44"
  if (k <= 3200) return "#ffc478"
  if (k <= 4700) return "#fff0d6"
  return "#d8ebff"
}

function lightDisplayColorHex(dev) {
  if (!dev || dev.domain !== "light" || !dev.isOn) return ""
  var hex = String(dev.rgbHex || "").trim()
  if (HEX_COLOR_RE.test(hex)) return hex
  return kelvinToPreviewHex(dev.colorTempKelvin)
}

function clampKelvinForLight(dev, kelvin) {
  var k = Math.round(Number(kelvin) || 2700)
  var lo = (dev && Number(dev.minKelvin) >= 1500) ? Number(dev.minKelvin) : 2000
  var hi = (dev && Number(dev.maxKelvin) >= lo) ? Number(dev.maxKelvin) : 6500
  return Math.max(lo, Math.min(hi, k))
}

function buildMoodPayload(dev, mood) {
  if (!mood) return null
  var bp = Math.max(1, Math.min(100, Math.round(Number(mood.brightnessPct) || 60)))
  var out = { brightnessPct: bp }
  if (dev && mood.preferRgb && dev.supportsColor && mood.rgb) {
    out.rgbColor = mood.rgb
  } else if (dev && dev.supportsColorTemp) {
    out.colorTempKelvin = clampKelvinForLight(dev, mood.kelvin)
  } else if (dev && dev.supportsColor && mood.rgb) {
    out.rgbColor = mood.rgb
  }
  return out
}

function effectSupportingMemberCount(dev, devices) {
  if (!dev || dev.domain !== "light" || !dev.isGroup) return 0
  var members = toArray(dev.memberIds)
  if (members.length === 0) return 0
  var byId = {}
  var ds = toArray(devices)
  for (var i = 0; i < ds.length; i++) if (ds[i] && ds[i].entityId) byId[ds[i].entityId] = ds[i]
  var cnt = 0
  for (var m = 0; m < members.length; m++) {
    var md = byId[members[m]]
    if (md && toArray(md.effects).length > 0) cnt++
  }
  return cnt
}

function effectTargetIdsForLight(dev, devices, effectName) {
  if (!dev || dev.domain !== "light" || !ENTITY_RE.test(String(dev.entityId || ""))) return []
  if (!dev.isGroup) return [dev.entityId]
  var members = toArray(dev.memberIds)
  if (members.length === 0) return [dev.entityId]
  var byId = {}
  var ds = toArray(devices)
  for (var i = 0; i < ds.length; i++) if (ds[i] && ds[i].entityId) byId[ds[i].entityId] = ds[i]
  var ef = String(effectName || "")
  var matched = []
  var anyMemberFound = false
  for (var m = 0; m < members.length; m++) {
    var md = byId[members[m]]
    if (!md) continue
    anyMemberFound = true
    var effs = toArray(md.effects)
    if (effs.indexOf(ef) >= 0 && ENTITY_RE.test(String(md.entityId || ""))) {
      matched.push(md.entityId)
    }
  }
  if (matched.length > 0) return matched
  return anyMemberFound ? [] : [dev.entityId]
}

// Strict explicit target match only: never match by name, and only show scenes in a light's tray
// whose ENTIRE declared target set is contained within this light (or this light group's members)
// so activating from a single-light tray can never unexpectedly change unrelated devices.
function matchingScenesForLight(dev, scenes) {
  if (!dev || dev.domain !== "light") return []
  var scs = toArray(scenes)
  var allowed = {}
  if (dev.entityId) allowed[String(dev.entityId)] = true
  var members = toArray(dev.memberIds)
  for (var m = 0; m < members.length; m++) {
    if (members[m]) allowed[String(members[m])] = true
  }
  var out = []
  for (var i = 0; i < scs.length; i++) {
    var sc = scs[i]
    if (!sc || sc.domain !== "scene" || sc.targetsTruncated) continue
    var targets = toArray(sc.targetEntityIds)
    if (targets.length === 0) continue
    if (sc.targetCount !== undefined && Number(sc.targetCount) !== targets.length) continue
    var allContained = true
    for (var t = 0; t < targets.length; t++) {
      if (!allowed[String(targets[t])]) {
        allContained = false
        break
      }
    }
    if (allContained) out.push(sc)
    if (out.length >= 8) break
  }
  return out
}

function hasLightExtras(dev, scenes) {
  if (!dev || dev.domain !== "light") return false
  if (dev.supportsColor || dev.supportsColorTemp) return true
  if (toArray(dev.effects).length > 0) return true
  return matchingScenesForLight(dev, scenes).length > 0
}

function filterScenes(scenes, query) {
  var list = toArray(scenes)
  var q = String(query || "").trim().toLowerCase()
  if (!q) return list
  var out = []
  for (var i = 0; i < list.length; i++) {
    var sc = list[i]
    if (!sc) continue
    var hay = (String(sc.name || "") + " " + String(sc.groupName || "") + " " + String(sc.entityId || "")).toLowerCase()
    if (hay.indexOf(q) !== -1) out.push(sc)
  }
  return out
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
    {
      entityId: "light.living_room", domain: "light", name: "Living Room Lights", state: "on", isOn: true,
      dimmable: true, brightnessPct: 60, supportsColor: true, supportsColorTemp: true,
      rgbHex: "#ff9e44", colorTempKelvin: 2700, minKelvin: 2000, maxKelvin: 6500,
      effects: ["Candle", "Fireplace", "Aurora"], effect: "",
      isGroup: true, memberCount: 3, memberIds: ["light.office_desk", "light.kitchen_strip"], guarded: false
    },
    {
      entityId: "light.office_desk", domain: "light", name: "Office Desk Lamp", state: "on", isOn: true,
      dimmable: true, brightnessPct: 80, supportsColor: true, supportsColorTemp: true,
      rgbHex: "#06b6d4", colorTempKelvin: 4000, minKelvin: 2000, maxKelvin: 6500,
      effects: ["Focus", "Colorloop"], effect: "",
      isGroup: false, memberCount: 0, memberIds: [], guarded: false
    },
    {
      entityId: "light.kitchen_strip", domain: "light", name: "Kitchen Under-Cabinet", state: "on", isOn: true,
      dimmable: true, brightnessPct: 45, supportsColor: true, supportsColorTemp: true,
      rgbHex: "#8b5cf6", colorTempKelvin: 3000, minKelvin: 2000, maxKelvin: 6500,
      effects: ["Rainbow", "Prism"], effect: "",
      isGroup: false, memberCount: 0, memberIds: [], guarded: false
    },
    {
      entityId: "switch.coffee_espresso", domain: "switch", name: "Espresso Machine", state: "on", isOn: true,
      dimmable: false, brightnessPct: -1, supportsColor: false, supportsColorTemp: false,
      rgbHex: "", colorTempKelvin: 0, minKelvin: 2000, maxKelvin: 6500, effects: [], effect: "",
      isGroup: false, memberCount: 0, memberIds: [], guarded: false
    },
    {
      entityId: "light.bedroom_lamp", domain: "light", name: "Bedroom Nightstand", state: "off", isOn: false,
      dimmable: true, brightnessPct: 0, supportsColor: false, supportsColorTemp: true,
      rgbHex: "", colorTempKelvin: 2700, minKelvin: 2200, maxKelvin: 6500, effects: [], effect: "",
      isGroup: false, memberCount: 0, memberIds: [], guarded: false
    },
    {
      entityId: "lock.front_door", domain: "lock", name: "Front Door Lock", state: "locked", isOn: false,
      dimmable: false, brightnessPct: -1, supportsColor: false, supportsColorTemp: false,
      rgbHex: "", colorTempKelvin: 0, minKelvin: 2000, maxKelvin: 6500, effects: [], effect: "",
      isGroup: false, memberCount: 0, memberIds: [], guarded: true
    }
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
    { entityId: "scene.focus_work", domain: "scene", name: "Focus Work", groupName: "Office", targetEntityIds: ["light.office_desk"], targetCount: 1, targetsTruncated: false },
    { entityId: "scene.movie_night", domain: "scene", name: "Movie Night", groupName: "Living Room", targetEntityIds: ["light.living_room"], targetCount: 1, targetsTruncated: false },
    { entityId: "scene.relax_warm", domain: "scene", name: "Relax Warm", groupName: "Living Room", targetEntityIds: ["light.living_room"], targetCount: 1, targetsTruncated: false },
    { entityId: "scene.goodnight", domain: "scene", name: "Goodnight All Off", groupName: "", targetEntityIds: ["light.living_room", "light.bedroom_lamp"], targetCount: 2, targetsTruncated: false },
    { entityId: "script.brew_morning", domain: "script", name: "Morning Warmup", groupName: "", targetEntityIds: [], targetCount: 0, targetsTruncated: false }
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
    summary: { lightsOn: 3, lightsTotal: 4, devicesTotal: 6, sensorsTotal: 4, scenesTotal: 5 }
  }
}
