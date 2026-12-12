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

  assert.equal(M.computeHealthState(false, false), "setup")
  assert.equal(M.computeHealthState(true, false), "error")
  assert.equal(M.computeHealthState(true, true), "ok")

  const merged = M.mergeInlineSettings({ refreshIntervalSec: 15 }, { favorites: "light.a" })
  assert.equal(merged.refreshIntervalSec, 15)
  assert.equal(merged.favorites, "light.a")

  const tip = M.buildBarTooltip(true, true, demo.summary, { title: "<b>HomeLens</b>" })
  assert.equal(tip.includes("<b>"), false)
  assert.equal(tip.includes("&lt;b&gt;"), true)
})

test("guarded lock and cover confirmation binds strictly to exact device and action", () => {
  const lockedDoor = { entityId: "lock.front_door", domain: "lock", state: "locked", isOn: false }
  const unlockedDoor = { entityId: "lock.front_door", domain: "lock", state: "unlocked", isOn: true }
  const otherLock = { entityId: "lock.back_door", domain: "lock", state: "locked", isOn: false }

  // First click arms specific unlock action
  const r1 = M.resolveArmedAction("", lockedDoor)
  assert.equal(r1.guarded, true)
  assert.equal(r1.match, false)
  assert.equal(r1.nextKey, "lock:lock.front_door:unlock")
  assert.equal(r1.action.labelKey, "action.confirmUnlock")

  // Second click with unchanged state confirms unlock
  const r2 = M.resolveArmedAction(r1.nextKey, lockedDoor)
  assert.equal(r2.match, true)
  assert.equal(r2.action.service, "unlock")

  // If state flipped remotely to unlocked before second click, MUST NOT execute opposite action
  const rFlipped = M.resolveArmedAction(r1.nextKey, unlockedDoor)
  assert.equal(rFlipped.match, false)
  assert.equal(rFlipped.nextKey, "lock:lock.front_door:lock")
  assert.equal(rFlipped.action.labelKey, "action.confirmLock")
  assert.equal(M.isArmedKeyValidForDevices(r1.nextKey, [unlockedDoor]), false)

  // Clicking a different lock must require fresh confirmation
  const rOther = M.resolveArmedAction(r1.nextKey, otherLock)
  assert.equal(rOther.match, false)
  assert.equal(rOther.nextKey, "lock:lock.back_door:unlock")

  // Cover open/close action binding
  const openGarage = { entityId: "cover.garage", domain: "cover", state: "open", isOn: true }
  const closedGarage = { entityId: "cover.garage", domain: "cover", state: "closed", isOn: false }
  const c1 = M.resolveArmedAction("", openGarage)
  assert.equal(c1.nextKey, "cover:cover.garage:close_cover")
  assert.equal(c1.action.labelKey, "action.confirmClose")
  const cFlipped = M.resolveArmedAction(c1.nextKey, closedGarage)
  assert.equal(cFlipped.match, false)
  assert.equal(cFlipped.nextKey, "cover:cover.garage:open_cover")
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
