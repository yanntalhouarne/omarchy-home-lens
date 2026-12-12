import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "HomeModel.js" as Model

// HomeLens: Native Home Assistant bar cockpit for Omarchy.
BarWidget {
  id: root

  property bool popupOpen: false
  property string activeTab: "favorites" // "favorites" | "devices" | "climate" | "scenes"
  property bool demoMode: false

  readonly property int refreshIntervalSec: Math.max(8, Math.min(120, Math.round(Number(setting("refreshIntervalSec", 15)) || 15)))
  readonly property bool showBarCount: setting("showBarCount", false) === true
  readonly property bool readOnlyMode: setting("readOnlyMode", false) === true
  readonly property string favoritesSetting: String(setting("favorites", "") || "")

  property bool configured: false
  property bool connected: false
  property string baseUrl: ""
  property bool tlsUntrusted: false
  property string pendingFingerprint: ""
  property string pendingFingerprintHex: ""
  property string pendingUrl: ""
  property string lastError: ""

  property var devicesList: []
  property var thermostatsList: []
  property var sensorsList: []
  property var scenesList: []
  property var summaryInfo: ({ lightsOn: 0, lightsTotal: 0, devicesTotal: 0, sensorsTotal: 0, scenesTotal: 0 })

  property bool loadingSnapshot: false
  property bool savingConfig: false
  property bool scanningHa: false
  property bool scanDone: false
  property var discoveredServers: []
  property string pastedToken: ""
  property string toastText: ""
  property bool toastIsError: false

  readonly property var demoData: demoMode ? Model.buildDemoState() : null
  readonly property bool effectiveConfigured: demoMode ? true : configured
  readonly property bool effectiveConnected: demoMode ? true : connected
  readonly property string effectiveBaseUrl: (demoMode && demoData) ? demoData.baseUrl : baseUrl
  readonly property var effectiveDevices: (demoMode && demoData) ? demoData.devices : devicesList
  readonly property var effectiveThermostats: (demoMode && demoData) ? demoData.thermostats : thermostatsList
  readonly property var effectiveSensors: (demoMode && demoData) ? demoData.sensors : sensorsList
  readonly property var effectiveScenes: (demoMode && demoData) ? demoData.scenes : scenesList
  readonly property var effectiveSummary: (demoMode && demoData) ? demoData.summary : summaryInfo
  readonly property string effectiveFavoritesCsv: (demoMode && demoData) ? demoData.favoritesCsv : favoritesSetting

  readonly property string healthState: Model.computeHealthState(effectiveConfigured, effectiveConnected)
  readonly property int lightsOn: (effectiveSummary && Number(effectiveSummary.lightsOn)) ? Number(effectiveSummary.lightsOn) : 0
  readonly property string pluginDir: {
    var u = String(Qt.resolvedUrl("."))
    if (u.indexOf("file://") === 0) u = u.slice(7)
    return u.replace(/\/+$/, "")
  }
  readonly property string helperPath: pluginDir + "/helpers/home_helper.py"

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n").toString()
  }

  function _showToast(msg, isErr) {
    toastText = Model.truncateText(msg, 150)
    toastIsError = Boolean(isErr)
    if (toastText) toastTimer.restart()
  }

  function _persistPatch(patch) {
    var next = Model.mergeInlineSettings(root.settings, patch)
    next.id = root.moduleName
    root.settings = next
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function") {
      root.bar.shell.updateEntryInline(root.moduleName, next)
    }
  }

  function open(tab) {
    if (tab) activeTab = tab
    popupOpen = true
    if (!demoMode) refreshSnapshot()
  }

  function close() {
    popupOpen = false
  }

  function refreshSnapshot() {
    if (demoMode || snapshotProc.running) return
    loadingSnapshot = true
    snapshotProc.buf = ""
    snapshotProc.command = ["python3", "-B", helperPath, "snapshot"]
    snapshotProc.running = true
    snapshotWatchdog.restart()
  }

  function discoverServers() {
    if (demoMode || discoverProc.running) return
    scanningHa = true
    scanDone = false
    discoverProc.buf = ""
    discoverProc.command = ["python3", "-B", helperPath, "discover"]
    discoverProc.running = true
  }

  function pasteTokenFromClipboard() {
    if (demoMode || pasteProc.running) return
    pasteProc.buf = ""
    pasteProc.command = ["wl-paste", "--no-newline"]
    pasteProc.running = true
  }

  function saveConfig(urlVal, tokenVal, pinHex) {
    if (demoMode) {
      _showToast(strings.t("toast.connected"), false)
      return
    }
    if (saveProc.running) {
      saveProc.payload = ""
      saveProc.stdinEnabled = false
      saveProc.running = false
    }
    savingConfig = true
    lastError = ""
    saveProc.buf = ""
    saveProc.payload = JSON.stringify({
      url: String(urlVal || "").trim(),
      token: String(tokenVal || "").trim(),
      pinFingerprint: String(pinHex || "").trim()
    })
    saveProc.stdinEnabled = true
    saveProc.command = ["python3", "-B", helperPath, "save-config"]
    saveProc.running = true
  }

  function clearConfig() {
    if (demoMode || clearProc.running) return
    clearProc.buf = ""
    clearProc.command = ["python3", "-B", helperPath, "clear-config"]
    clearProc.running = true
  }

  function callService(domain, service, entityId, label, extra) {
    if (readOnlyMode) return
    if (demoMode) {
      _showToast(strings.t("toast.toggled").arg(label || entityId), false)
      return
    }
    if (svcProc.running) {
      svcProc.payload = ""
      svcProc.stdinEnabled = false
      svcProc.running = false
    }
    var req = { domain: domain, service: service, entityId: entityId }
    if (extra) {
      if (extra.brightnessPct !== undefined) req.brightnessPct = extra.brightnessPct
      if (extra.temperature !== undefined) req.temperature = extra.temperature
    }
    svcProc.buf = ""
    svcProc.targetLabel = String(label || entityId)
    svcProc.isScene = (domain === "scene" || domain === "script")
    svcProc.payload = JSON.stringify(req)
    svcProc.stdinEnabled = true
    svcProc.command = ["python3", "-B", helperPath, "call-service"]
    svcProc.running = true
  }

  function toggleFavorite(entityId) {
    var nextCsv = Model.toggleFavoriteCsv(effectiveFavoritesCsv, entityId)
    if (!demoMode) _persistPatch({ favorites: nextCsv })
  }

  function openHaWeb(pathSuffix) {
    var url = Model.buildHaWebUrl(effectiveBaseUrl, pathSuffix || "/")
    if (!url) return
    if (demoMode) {
      _showToast(url, false)
      return
    }
    Quickshell.execDetached(["xdg-open", url])
  }

  Component.onCompleted: {
    if (!demoMode) refreshSnapshot()
  }

  Component.onDestruction: {
    snapshotWatchdog.stop()
    if (snapshotProc.running) snapshotProc.running = false
    if (saveProc.running) {
      saveProc.payload = ""
      saveProc.stdinEnabled = false
      saveProc.running = false
    }
    if (svcProc.running) {
      svcProc.payload = ""
      svcProc.stdinEnabled = false
      svcProc.running = false
    }
  }

  Timer {
    id: pollTimer
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: !root.demoMode && root.configured
    onTriggered: root.refreshSnapshot()
  }

  Timer {
    id: snapshotWatchdog
    interval: 14000
    onTriggered: {
      if (snapshotProc.running) {
        snapshotProc.running = false
        snapshotProc.buf = ""
        root.loadingSnapshot = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: postActionTimer
    interval: 850
    onTriggered: root.refreshSnapshot()
  }

  Timer {
    id: toastTimer
    interval: 3000
    onTriggered: {
      root.toastText = ""
      root.toastIsError = false
    }
  }

  Process {
    id: snapshotProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { snapshotProc.buf += line } }
    onExited: function() {
      snapshotWatchdog.stop()
      root.loadingSnapshot = false
      if (!snapshotProc.buf) return
      try {
        var d = JSON.parse(snapshotProc.buf)
        if (!d) return
        root.configured = Boolean(d.configured)
        root.connected = Boolean(d.connected)
        root.baseUrl = String(d.baseUrl || "")
        root.tlsUntrusted = Boolean(d.tlsUntrusted)
        root.pendingFingerprint = String(d.fingerprint || "")
        root.pendingFingerprintHex = String(d.fingerprintHex || "")
        root.pendingUrl = String(d.baseUrl || "")
        root.lastError = String(d.error || "")
        if (d.ok && d.connected) {
          root.devicesList = d.devices || []
          root.thermostatsList = d.thermostats || []
          root.sensorsList = d.sensors || []
          root.scenesList = d.scenes || []
          if (d.summary) root.summaryInfo = d.summary
        }
      } catch (e) {}
    }
  }

  Process {
    id: discoverProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { discoverProc.buf += line } }
    onExited: function() {
      root.scanningHa = false
      root.scanDone = true
      try {
        var d = JSON.parse(discoverProc.buf || "{}")
        if (d && d.ok) root.discoveredServers = d.servers || []
      } catch (e) {}
    }
  }

  Process {
    id: pasteProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { pasteProc.buf += line } }
    onExited: function() {
      var val = String(pasteProc.buf || "").trim()
      if (val) {
        root.pastedToken = ""
        root.pastedToken = val
      }
    }
  }

  Process {
    id: saveProc
    property string buf: ""
    property string payload: ""
    onStarted: {
      if (stdinEnabled && payload) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: SplitParser { onRead: function(line) { saveProc.buf += line } }
    onExited: function() {
      root.savingConfig = false
      try {
        var d = JSON.parse(saveProc.buf || "{}")
        if (d && d.ok) {
          root.configured = true
          root.connected = true
          root.tlsUntrusted = false
          root.pendingFingerprint = ""
          root.pendingFingerprintHex = ""
          root.lastError = ""
          root._showToast(strings.t("toast.connected"), false)
          panel.onConfigSaved()
          root.refreshSnapshot()
        } else if (d && d.tlsUntrusted) {
          root.tlsUntrusted = true
          root.pendingUrl = String(d.baseUrl || "")
          root.pendingFingerprint = String(d.fingerprint || "")
          root.pendingFingerprintHex = String(d.fingerprintHex || "")
          root.lastError = String(d.error || "")
        } else {
          root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
        }
      } catch (e) {
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: clearProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { clearProc.buf += line } }
    onExited: function() {
      root.configured = false
      root.connected = false
      root.baseUrl = ""
      root.devicesList = []
      root.thermostatsList = []
      root.sensorsList = []
      root.scenesList = []
      root._showToast(strings.t("toast.disconnected"), false)
    }
  }

  Process {
    id: svcProc
    property string buf: ""
    property string payload: ""
    property string targetLabel: ""
    property bool isScene: false
    onStarted: {
      if (stdinEnabled && payload) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: SplitParser { onRead: function(line) { svcProc.buf += line } }
    onExited: function() {
      try {
        var d = JSON.parse(svcProc.buf || "{}")
        if (d && d.ok) {
          var key = svcProc.isScene ? "toast.sceneTriggered" : "toast.toggled"
          root._showToast(strings.t(key).arg(svcProc.targetLabel), false)
          postActionTimer.restart()
        } else {
          root._showToast((d && d.error) ? String(d.error) : strings.t("error.requestFailed"), true)
        }
      } catch (e) {
        root._showToast(strings.t("error.requestFailed"), true)
      }
    }
  }

  // ==================== COMPACT BAR INDICATOR ====================
  WidgetButton {
    id: button
    bar: root.bar
    text: ""
    labelVisible: false
    hasVisualContent: true
    fixedWidth: root.vertical ? -1 : Math.ceil(barRow.implicitWidth + Style.spaceReal(9))
    fixedHeight: root.vertical ? Math.ceil(barRow.implicitHeight + Style.spaceReal(7)) : -1
    tooltipText: Model.buildBarTooltip(root.effectiveConfigured, root.effectiveConnected, root.effectiveSummary, {
      title: strings.t("plugin.name"),
      lightsOn: strings.t("tooltip.lightsOn"),
      devices: strings.t("tooltip.devices"),
      notConfigured: strings.t("tooltip.notConfigured"),
      unreachable: strings.t("tooltip.unreachable"),
      hint: strings.t("tooltip.hint")
    })

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) {
        if (root.effectiveBaseUrl) root.openHaWeb("/")
        else root.open("favorites")
      } else if (mouseButton === Qt.RightButton) {
        if (root.popupOpen && root.activeTab === "devices") root.close()
        else root.open("devices")
      } else {
        if (root.popupOpen) root.close()
        else root.open("favorites")
      }
    }

    Row {
      id: barRow
      anchors.centerIn: parent
      spacing: Style.space(4)

      HomeLensIcon {
        id: barIcon
        width: Math.max(15, Math.round(Style.font.body + 2))
        height: width
        anchors.verticalCenter: parent.verticalCenter
        iconColor: {
          if (!root.effectiveConfigured) return root.bar ? root.bar.barForeground : Commons.Color.foreground
          if (!root.effectiveConnected) return Commons.Color.warning
          return root.lightsOn > 0 ? Commons.Color.accent : (root.bar ? root.bar.barForeground : Commons.Color.foreground)
        }
      }

      PlainText {
        visible: root.showBarCount && !root.vertical && root.effectiveConnected && root.lightsOn > 0
        text: String(root.lightsOn)
        color: root.bar ? root.bar.barForeground : Commons.Color.foreground
        font.family: root.bar ? root.bar.fontFamily : Style.font.family
        font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
        font.bold: true
        anchors.verticalCenter: parent.verticalCenter
      }
    }
  }

  // ==================== 4-TAB KEYBOARD DASHBOARD PANEL ====================
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: panel.defaultFocusTarget
    contentWidth: popup.fittedContentWidth(Style.space(544))
    contentHeight: popup.fittedContentHeight(panel.implicitHeight)

    HomePanelContent {
      id: panel
      width: parent.width
      open: root.popupOpen
      strings: strings
      activeTab: root.activeTab
      configured: root.effectiveConfigured
      connected: root.effectiveConnected
      baseUrl: root.effectiveBaseUrl
      readOnlyMode: root.readOnlyMode
      tlsUntrusted: root.tlsUntrusted
      pendingFingerprint: root.pendingFingerprint
      pendingFingerprintHex: root.pendingFingerprintHex
      pendingUrl: root.pendingUrl
      lastError: root.lastError
      devicesList: root.effectiveDevices
      thermostatsList: root.effectiveThermostats
      sensorsList: root.effectiveSensors
      scenesList: root.effectiveScenes
      summaryInfo: root.effectiveSummary
      favoritesCsv: root.effectiveFavoritesCsv
      loadingSnapshot: root.loadingSnapshot
      savingConfig: root.savingConfig
      scanningHa: root.scanningHa
      scanDone: root.scanDone
      discoveredServers: root.discoveredServers
      pastedToken: root.pastedToken
      toastText: root.toastText
      toastIsError: root.toastIsError

      onTabSelected: function(tab) { root.activeTab = tab }
      onCloseRequested: root.close()
      onRefreshRequested: root.refreshSnapshot()
      onDiscoverRequested: root.discoverServers()
      onPasteTokenRequested: root.pasteTokenFromClipboard()
      onSaveConfigRequested: function(u, t, p) { root.saveConfig(u, t, p) }
      onClearConfigRequested: root.clearConfig()
      onCallServiceRequested: function(dom, svc, eid, lbl, extra) { root.callService(dom, svc, eid, lbl, extra) }
      onToggleFavoriteRequested: function(eid) { root.toggleFavorite(eid) }
      onOpenHaWebRequested: function(sfx) { root.openHaWeb(sfx) }
    }
  }
}
