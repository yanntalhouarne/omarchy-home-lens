import test from "node:test"
import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import vm from "node:vm"
import { fileURLToPath } from "node:url"

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const repoRoot = path.resolve(__dirname, "..")

function loadModel() {
  const src = fs.readFileSync(path.join(repoRoot, "HomeModel.js"), "utf8").replace(/^\.pragma\s+library\s*/m, "")
  const ctx = vm.createContext({ Math, Date, Number, String, Boolean, Array, Object, JSON, encodeURIComponent, isFinite })
  vm.runInContext(src, ctx, { filename: "HomeModel.js" })
  return ctx
}

const M = loadModel()

test("URL sanitization, favorites CSV, filtering, and neutralized tooltips work safely", () => {
  assert.equal(M.sanitizeBaseUrl("https://home.local:8123/"), "https://home.local:8123")
  assert.equal(M.sanitizeBaseUrl("http://192.168.1.50:8123"), "http://192.168.1.50:8123")
  assert.equal(M.sanitizeBaseUrl("javascript:alert(1)"), "")
  assert.equal(M.buildHaWebUrl("https://home.local:8123/", "profile/security"), "https://home.local:8123/profile/security")
  assert.equal(M.buildHaWebUrl("bad://x", "/"), "")

  let csv = "light.office_desk,switch.coffee_espresso"
  assert.equal(M.isFavorite(csv, "light.office_desk"), true)
  csv = M.toggleFavoriteCsv(csv, "scene.focus_work")
  assert.equal(csv, "light.office_desk,switch.coffee_espresso,scene.focus_work")
  csv = M.toggleFavoriteCsv(csv, "light.office_desk")
  assert.equal(csv, "switch.coffee_espresso,scene.focus_work")
  assert.equal(M.toggleFavoriteCsv(csv, "INVALID!ENTITY"), csv)

  const demo = M.buildDemoState()
  assert.equal(M.filterDevices(demo.devices, "", "all").length, 6)
  assert.equal(M.filterDevices(demo.devices, "", "on").length, 4)
  assert.equal(M.filterDevices(demo.devices, "", "lights").length, 4)
  assert.equal(M.filterDevices(demo.devices, "", "switches").length, 1)
  assert.equal(M.filterDevices(demo.devices, "", "other").length, 1)
  assert.equal(M.filterDevices(demo.devices, "espresso", "all").length, 1)
  assert.equal(M.collectFavorites(demo.devices, demo.scenes, demo.sensors, demo.favoritesCsv).length, 5)
  // Active dimmable lights prefers leaf lights over light groups & averages brightness
  assert.deepEqual(Array.from(M.activeDimmableLightIds(demo.devices)), ["light.office_desk", "light.kitchen_strip"])
  assert.deepEqual(Array.from(M.activeColorLightIds(demo.devices)), ["light.office_desk", "light.kitchen_strip"])
  assert.deepEqual(Array.from(M.activeColorTempLightIds(demo.devices)), ["light.office_desk", "light.kitchen_strip"])
  assert.equal(M.averageActiveBrightness(demo.devices), 63)

  // Light color spectrum, Kelvin clamping, live tint, matching scenes, and scene filtering
  assert.deepEqual(Array.from(M.hueFractionToRgb(0)), [255, 0, 0])
  assert.deepEqual(Array.from(M.hueFractionToRgb(1 / 3)), [0, 255, 0])
  assert.deepEqual(Array.from(M.hueFractionToRgb(2 / 3)), [0, 0, 255])
  assert.equal(M.lightDisplayColorHex(demo.devices[0]), "#ff9e44")
  assert.equal(M.lightDisplayColorHex({ domain: "light", isOn: true, rgbHex: "", colorTempKelvin: 2700 }), "#ffc478")
  assert.equal(M.lightDisplayColorHex(demo.devices[4]), "")
  assert.equal(M.clampKelvinForLight({ minKelvin: 2200, maxKelvin: 5000 }, 6000), 5000)
  assert.equal(M.clampKelvinForLight({ minKelvin: 2200, maxKelvin: 5000 }, 2000), 2200)
  const lrScenes = M.matchingScenesForLight(demo.devices[0], demo.scenes)
  assert.ok(lrScenes.some((s) => s.entityId === "scene.movie_night"))
  assert.ok(lrScenes.some((s) => s.entityId === "scene.focus_work")) // strictly contained member light.office_desk
  // Multi-device scene touching unrelated light.bedroom_lamp MUST NOT appear in Living Room tray
  assert.equal(lrScenes.some((s) => s.entityId === "scene.goodnight"), false)
  // Name-only groupName match with no/other declared targets MUST NOT match
  assert.equal(
    M.matchingScenesForLight(demo.devices[0], [
      { entityId: "scene.fake_name", domain: "scene", name: "Fake", groupName: "Living Room", targetEntityIds: [], targetCount: 0, targetsTruncated: false },
      { entityId: "scene.other_target", domain: "scene", name: "Other", groupName: "Living Room", targetEntityIds: ["light.bedroom_lamp"], targetCount: 1, targetsTruncated: false },
      { entityId: "scene.trunc", domain: "scene", name: "Trunc", groupName: "Living Room", targetEntityIds: ["light.living_room"], targetCount: 40, targetsTruncated: true }
    ]).length,
    0
  )

  // Mixed light group effect routing targets only members supporting that exact effect
  const mixedDevices = [
    { entityId: "light.all_lights", domain: "light", isGroup: true, memberCount: 2, memberIds: ["light.strip", "light.lamp"], effects: ["sunset", "movie"] },
    { entityId: "light.strip", domain: "light", isGroup: false, memberIds: [], effects: ["sunset", "movie"] },
    { entityId: "light.lamp", domain: "light", isGroup: false, memberIds: [], effects: [] }
  ]
  assert.equal(M.effectSupportingMemberCount(mixedDevices[0], mixedDevices), 1)
  assert.deepEqual(Array.from(M.effectTargetIdsForLight(mixedDevices[0], mixedDevices, "sunset")), ["light.strip"])
  assert.deepEqual(Array.from(M.effectTargetIdsForLight(mixedDevices[0], mixedDevices, "unknown_ef")), [])

  // Built-in lighting mood payloads respect capability & mutual exclusivity
  const movieRgb = M.buildMoodPayload({ supportsColor: true, supportsColorTemp: true, minKelvin: 2000, maxKelvin: 6500 }, M.MOOD_PRESETS[1])
  assert.equal(movieRgb.brightnessPct, 22)
  assert.ok(Array.from(movieRgb.rgbColor).length === 3)
  assert.equal(movieRgb.colorTempKelvin, undefined)
  const movieCt = M.buildMoodPayload({ supportsColor: false, supportsColorTemp: true, minKelvin: 2200, maxKelvin: 6500 }, M.MOOD_PRESETS[1])
  assert.equal(movieCt.colorTempKelvin, 2200)
  assert.equal(movieCt.rgbColor, undefined)

  assert.equal(M.hasLightExtras(demo.devices[0], demo.scenes), true)
  assert.equal(M.hasLightExtras(demo.devices[3], demo.scenes), false)
  assert.equal(M.filterScenes(demo.scenes, "living room").length, 2)
  assert.equal(M.filterScenes(demo.scenes, "focus").length, 1)

  assert.equal(M.computeHealthState(false, false), "setup")
  assert.equal(M.computeHealthState(true, false), "error")
  assert.equal(M.computeHealthState(true, true), "ok")

  const merged = M.mergeInlineSettings({ refreshIntervalSec: 15 }, { favorites: "light.a" })
  assert.equal(merged.refreshIntervalSec, 15)
  assert.equal(merged.favorites, "light.a")

  const tip = M.buildBarTooltip(true, true, demo.summary, { title: "<b>HomeLens</b>" }, "Home")
  assert.equal(tip.includes("<b>"), false)
  assert.equal(tip.includes("&lt;b&gt;"), true)
  assert.equal(tip.includes("Home"), true)

  // Per-instance favorites scoping + legacy CSV backward compatibility
  assert.equal(M.favoritesCsvForInstance("light.a,switch.b", "default"), "light.a,switch.b")
  assert.equal(M.favoritesCsvForInstance("light.a,switch.b", "cabin-123"), "")
  let scoped = M.toggleFavoriteForInstance("light.a", "cabin-123", "light.porch")
  assert.equal(M.favoritesCsvForInstance(scoped, "default"), "light.a")
  assert.equal(M.favoritesCsvForInstance(scoped, "cabin-123"), "light.porch")
  scoped = M.toggleFavoriteForInstance(scoped, "cabin-123", "light.porch")
  assert.equal(M.favoritesCsvForInstance(scoped, "cabin-123"), "")
  assert.equal(M.favoritesCsvForInstance(scoped, "default"), "light.a")
})

test("guarded lock and cover confirmation binds strictly to exact instance, origin, device, and action", () => {
  const lockedDoor = { entityId: "lock.front_door", domain: "lock", state: "locked", isOn: false }
  const unlockedDoor = { entityId: "lock.front_door", domain: "lock", state: "unlocked", isOn: true }
  const otherLock = { entityId: "lock.back_door", domain: "lock", state: "locked", isOn: false }
  const urlA = "https://home.local:8123"
  const urlB = "https://cabin.local:8123"

  // First click arms specific unlock action bound to instance A + origin A
  const r1 = M.resolveArmedAction("", lockedDoor, "home", urlA)
  assert.equal(r1.guarded, true)
  assert.equal(r1.match, false)
  assert.equal(r1.nextKey, "lock:home@https://home.local:8123:lock.front_door:unlock")
  assert.equal(r1.action.labelKey, "action.confirmUnlock")

  // Second click with unchanged instance, origin, and state confirms unlock
  const r2 = M.resolveArmedAction(r1.nextKey, lockedDoor, "home", urlA)
  assert.equal(r2.match, true)
  assert.equal(r2.action.service, "unlock")

  // Switching to instance B with an identically named lock MUST NOT execute on instance A key
  const rSwitch = M.resolveArmedAction(r1.nextKey, lockedDoor, "cabin", urlB)
  assert.equal(rSwitch.match, false)
  assert.equal(rSwitch.nextKey, "lock:cabin@https://cabin.local:8123:lock.front_door:unlock")
  assert.equal(M.isArmedKeyValidForDevices(r1.nextKey, [lockedDoor], "cabin", urlB), false)

  // If state flipped remotely to unlocked before second click, MUST NOT execute opposite action
  const rFlipped = M.resolveArmedAction(r1.nextKey, unlockedDoor, "home", urlA)
  assert.equal(rFlipped.match, false)
  assert.equal(rFlipped.nextKey, "lock:home@https://home.local:8123:lock.front_door:lock")
  assert.equal(rFlipped.action.labelKey, "action.confirmLock")
  assert.equal(M.isArmedKeyValidForDevices(r1.nextKey, [unlockedDoor], "home", urlA), false)

  // Clicking a different lock must require fresh confirmation
  const rOther = M.resolveArmedAction(r1.nextKey, otherLock, "home", urlA)
  assert.equal(rOther.match, false)
  assert.equal(rOther.nextKey, "lock:home@https://home.local:8123:lock.back_door:unlock")

  // Cover open/close action binding
  const openGarage = { entityId: "cover.garage", domain: "cover", state: "open", isOn: true }
  const closedGarage = { entityId: "cover.garage", domain: "cover", state: "closed", isOn: false }
  const c1 = M.resolveArmedAction("", openGarage, "home", urlA)
  assert.equal(c1.nextKey, "cover:home@https://home.local:8123:cover.garage:close_cover")
  assert.equal(c1.action.labelKey, "action.confirmClose")
  const cFlipped = M.resolveArmedAction(c1.nextKey, closedGarage, "home", urlA)
  assert.equal(cFlipped.match, false)
  assert.equal(cFlipped.nextKey, "cover:home@https://home.local:8123:cover.garage:open_cover")

  // All Lights Off and Remove Instance confirmation keys
  assert.notEqual(M.allLightsOffConfirmKey("home", urlA), M.allLightsOffConfirmKey("cabin", urlB))
  assert.equal(M.removeInstanceConfirmKey("cabin-123"), "remove:cabin-123")
  assert.equal(M.removeInstanceConfirmKey("../bad"), "")
})

test("static QML safety audit: PlainText, neutralized tooltips, no Array.isArray, no sh -c", () => {
  const qmlFiles = ["BarWidget.qml", "HomePanelContent.qml", "HomeLensIcon.qml", "PlainText.qml"]
  for (const file of qmlFiles) {
    const content = fs.readFileSync(path.join(repoRoot, file), "utf8")
    if (file !== "PlainText.qml") {
      assert.equal(/\bText\s*\{/.test(content), false, `${file} must use PlainText instead of raw Text`)
      assert.equal(/Array\.isArray\s*\(/.test(content), false, `${file} must use Model.toArray instead of Array.isArray`)
    } else {
      assert.equal(content.includes("textFormat: Text.PlainText"), true)
    }
    for (const match of content.matchAll(/tooltipText\s*:\s*([^\n]+)/g)) {
      const expr = match[1]
      assert.equal(
        expr.includes("Model.neutralizeMarkup(") || expr.includes("Model.buildBarTooltip("),
        true,
        `${file} tooltipText must neutralize markup: ${expr}`
      )
    }
    assert.equal(/["']sh["']\s*,\s*["']-c["']/.test(content), false, `${file} must not invoke sh -c`)
  }
})

test("i18n parity audit across all 7 locales and QML strings.t keys", () => {
  const i18nDir = path.join(repoRoot, "i18n")
  const en = JSON.parse(fs.readFileSync(path.join(i18nDir, "en.json"), "utf8"))
  const enKeys = Object.keys(en).sort()

  for (const file of ["BarWidget.qml", "HomePanelContent.qml"]) {
    const content = fs.readFileSync(path.join(repoRoot, file), "utf8")
    for (const match of content.matchAll(/strings\.t\(\s*"([^"]+)"\s*\)/g)) {
      assert.equal(Object.prototype.hasOwnProperty.call(en, match[1]), true, `Missing key '${match[1]}' in en.json (${file})`)
    }
  }

  const localeFiles = fs.readdirSync(i18nDir).filter((f) => f.endsWith(".json"))
  assert.ok(localeFiles.length >= 7, "should ship at least 7 locale catalogs")
  for (const lf of localeFiles) {
    const cat = JSON.parse(fs.readFileSync(path.join(i18nDir, lf), "utf8"))
    assert.deepEqual(Object.keys(cat).sort(), enKeys, `${lf} keys must match en.json`)
  }
})
