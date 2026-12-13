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
  property bool pollSuppressed: false
  property int configEpoch: 0
  property string activeInstanceId: ""
  property string activeInstanceName: ""
  property string baseUrl: ""
  property var instancesList: []
  property bool tlsUntrusted: false
  property string pendingInstanceId: ""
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
  property bool switchingInstance: false
  property bool scanningHa: false
  property bool scanDone: false
  readonly property bool mutatingConfig: savingConfig || switchingInstance || removeProc.running || clearProc.running
  property var discoveredServers: []
  property string toastText: ""
  property bool toastIsError: false

  readonly property var demoData: demoMode ? Model.buildDemoState() : null
  readonly property bool effectiveConfigured: demoMode ? true : configured
  readonly property bool effectiveConnected: demoMode ? true : connected
  readonly property string effectiveActiveInstanceId: (demoMode && demoData) ? demoData.activeInstanceId : activeInstanceId
  readonly property string effectiveActiveInstanceName: (demoMode && demoData) ? demoData.activeInstanceName : activeInstanceName
  readonly property string effectiveBaseUrl: (demoMode && demoData) ? demoData.baseUrl : baseUrl
  readonly property var effectiveInstances: (demoMode && demoData) ? demoData.instances : instancesList
  readonly property var effectiveDevices: (demoMode && demoData) ? demoData.devices : devicesList
  readonly property var effectiveThermostats: (demoMode && demoData) ? demoData.thermostats : thermostatsList
  readonly property var effectiveSensors: (demoMode && demoData) ? demoData.sensors : sensorsList
  readonly property var effectiveScenes: (demoMode && demoData) ? demoData.scenes : scenesList
  readonly property var effectiveSummary: (demoMode && demoData) ? demoData.summary : summaryInfo
  readonly property string effectiveFavoritesCsv: (demoMode && demoData) ? demoData.favoritesCsv : Model.favoritesCsvForInstance(favoritesSetting, activeInstanceId)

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
    panel.clearTokenInput()
  }

  function _cancelInFlightOps() {
    snapshotWatchdog.stop()
    postActionTimer.stop()
    svcWatchdog.stop()
    if (snapshotProc.running) { snapshotProc.running = false; snapshotProc.buf = "" }
    loadingSnapshot = false
    if (svcProc.running) {
      svcProc.payload = ""
      svcProc.stdinEnabled = false
      svcProc.running = false
      svcProc.buf = ""
    }
  }

  function _clearEntityState() {
    connected = false
    tlsUntrusted = false
    pendingInstanceId = ""
    pendingFingerprint = ""
    pendingFingerprintHex = ""
    pendingUrl = ""
    devicesList = []
    thermostatsList = []
    sensorsList = []
    scenesList = []
    summaryInfo = ({ lightsOn: 0, lightsTotal: 0, devicesTotal: 0, sensorsTotal: 0, scenesTotal: 0 })
  }

  function refreshSnapshot() {
    if (demoMode || pollSuppressed || savingConfig || switchingInstance || removeProc.running || clearProc.running || snapshotProc.running) return
    loadingSnapshot = true
    snapshotProc.buf = ""
    snapshotProc.reqEpoch = root.configEpoch
    snapshotProc.reqInstanceId = root.activeInstanceId
    snapshotProc.reqOrigin = Model.normalizeOriginKey(root.baseUrl)
    var cmd = ["python3", "-B", helperPath, "snapshot"]
    if (root.activeInstanceId) {
      cmd.push("--expected-instance")
      cmd.push(root.activeInstanceId)
    }
    if (root.baseUrl) {
      cmd.push("--expected-url")
      cmd.push(root.baseUrl)
    }
    snapshotProc.command = cmd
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
    pasteProc.command = ["python3", "-B", helperPath, "read-token-clipboard"]
    pasteProc.running = true
    pasteWatchdog.restart()
  }

  function saveConfig(editId, nameVal, urlVal, tokenVal, pinHex, addNew) {
    if (demoMode) {
      _showToast(strings.t("toast.connected"), false)
      return
    }
    if (root.mutatingConfig) return
    configEpoch++
    _cancelInFlightOps()
    savingConfig = true
    lastError = ""
    saveProc.buf = ""
    saveProc.reqEpoch = root.configEpoch
    saveProc.payload = JSON.stringify({
      id: String(editId || "").trim(),
      name: String(nameVal || "").trim(),
      url: String(urlVal || "").trim(),
      token: String(tokenVal || "").trim(),
      pinFingerprint: String(pinHex || "").trim(),
      addNew: Boolean(addNew)
    })
    saveProc.stdinEnabled = true
    saveProc.command = ["python3", "-B", helperPath, "save-config"]
    saveProc.running = true
    saveWatchdog.restart()
  }

  function selectInstance(instanceId) {
    var iid = String(instanceId || "").trim()
    if (!iid) return
    if (demoMode) {
      _showToast(strings.t("toast.switched").arg(iid), false)
      return
    }
    if (iid === root.activeInstanceId && root.connected) return
    if (root.mutatingConfig) return
    configEpoch++
    _cancelInFlightOps()
    _clearEntityState()
    switchingInstance = true
    lastError = ""
    selectProc.buf = ""
    selectProc.reqEpoch = root.configEpoch
    selectProc.command = ["python3", "-B", helperPath, "select-instance", "--id", iid]
    selectProc.running = true
  }

  function removeInstance(instanceId) {
    var iid = String(instanceId || "").trim()
    if (!iid || demoMode) return
    if (root.mutatingConfig) return
    configEpoch++
    _cancelInFlightOps()
    lastError = ""
    removeProc.buf = ""
    removeProc.reqEpoch = root.configEpoch
    removeProc.command = ["python3", "-B", helperPath, "remove-instance", "--id", iid]
    removeProc.running = true
  }

  function clearConfig() {
    if (demoMode || root.mutatingConfig) return
    configEpoch++
    _cancelInFlightOps()
    clearProc.buf = ""
    clearProc.reqEpoch = root.configEpoch
    clearProc.command = ["python3", "-B", helperPath, "clear-config"]
    clearProc.running = true
  }

  function callService(expectedInstanceId, expectedBaseUrl, domain, service, entityId, label, extra) {
    if (readOnlyMode) return
    if (demoMode) {
      _showToast(strings.t("toast.toggled").arg(label || entityId), false)
      return
    }
    if (savingConfig || switchingInstance || removeProc.running || clearProc.running) return
    var expId = String(expectedInstanceId || "").trim()
    var expUrl = String(expectedBaseUrl || "").trim()
    var expOrig = Model.normalizeOriginKey(expUrl)
    var curOrig = Model.normalizeOriginKey(root.baseUrl)
    if (!expId || !expOrig || expId !== root.activeInstanceId || (curOrig && expOrig !== curOrig)) {
      root._showToast(strings.t("error.requestFailed"), true)
      root.refreshSnapshot()
      return
    }
    if (svcProc.running) {
      svcWatchdog.stop()
      svcProc.payload = ""
      svcProc.stdinEnabled = false
      svcProc.running = false
    }
    var req = {
      domain: domain,
      service: service,
      entityId: entityId,
      expectedInstanceId: expId,
      expectedBaseUrl: expUrl,
      readOnly: root.readOnlyMode
    }
    if (extra) {
      if (extra.brightnessPct !== undefined) req.brightnessPct = extra.brightnessPct
      if (extra.rgbColor !== undefined) req.rgbColor = extra.rgbColor
      if (extra.colorTempKelvin !== undefined) req.colorTempKelvin = extra.colorTempKelvin
      if (extra.effect !== undefined) req.effect = extra.effect
      if (extra.temperature !== undefined) req.temperature = extra.temperature
      if (extra.entityIds && extra.entityIds.length > 0) req.entityIds = extra.entityIds
    }
    svcProc.buf = ""
    svcProc.reqEpoch = root.configEpoch
    svcProc.targetLabel = String(label || entityId)
    svcProc.isScene = (domain === "scene" || domain === "script")
    svcProc.payload = JSON.stringify(req)
    svcProc.stdinEnabled = true
    svcProc.command = ["python3", "-B", helperPath, "call-service"]
    svcProc.running = true
    svcWatchdog.restart()
  }

  function toggleFavorite(entityId) {
    if (demoMode) return
    var nextVal = Model.toggleFavoriteForInstance(favoritesSetting, activeInstanceId || "default", entityId)
    _persistPatch({ favorites: nextVal })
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
    saveWatchdog.stop()
    pasteWatchdog.stop()
    svcWatchdog.stop()
    postActionTimer.stop()
    if (snapshotProc.running) snapshotProc.running = false
    if (discoverProc.running) discoverProc.running = false
    if (pasteProc.running) pasteProc.running = false
    if (selectProc.running) selectProc.running = false
    if (removeProc.running) removeProc.running = false
    if (clearProc.running) clearProc.running = false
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
    running: !root.demoMode && root.configured && !root.pollSuppressed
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
    id: saveWatchdog
    interval: 16000
    onTriggered: {
      if (saveProc.running) {
        saveProc.payload = ""
        saveProc.stdinEnabled = false
        saveProc.running = false
        saveProc.buf = ""
        root.savingConfig = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: pasteWatchdog
    interval: 4000
    onTriggered: {
      if (pasteProc.running) {
        pasteProc.running = false
        pasteProc.buf = ""
        root._showToast(strings.t("error.requestFailed"), true)
      }
    }
  }

  Timer {
    id: svcWatchdog
    interval: 12000
    onTriggered: {
      if (svcProc.running) {
        svcProc.payload = ""
        svcProc.stdinEnabled = false
        svcProc.running = false
        svcProc.buf = ""
        root._showToast(strings.t("error.requestFailed"), true)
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
    property int reqEpoch: -1
    property string reqInstanceId: ""
    property string reqOrigin: ""
    stdout: SplitParser { onRead: function(line) { snapshotProc.buf += line } }
    onExited: function() {
      snapshotWatchdog.stop()
      root.loadingSnapshot = false
      var raw = snapshotProc.buf
      snapshotProc.buf = ""
      if (snapshotProc.reqEpoch !== root.configEpoch) return
      if (!raw) return
      try {
        var d = JSON.parse(raw)
        if (!d || d.staleOrigin) return
        var resId = String(d.activeInstanceId || "")
        var resUrl = String(d.baseUrl || "")
        var resOrig = Model.normalizeOriginKey(resUrl)
        if (snapshotProc.reqInstanceId && resId && resId !== snapshotProc.reqInstanceId) return
        if (snapshotProc.reqOrigin && resOrig && resOrig !== snapshotProc.reqOrigin) return
        root.configured = Boolean(d.configured)
        root.connected = Boolean(d.connected)
        root.activeInstanceId = resId
        root.activeInstanceName = String(d.activeInstanceName || "")
        root.baseUrl = resUrl
        root.instancesList = d.instances || []
        root.tlsUntrusted = Boolean(d.tlsUntrusted)
        root.pendingInstanceId = d.tlsUntrusted ? resId : ""
        root.pendingFingerprint = String(d.fingerprint || "")
        root.pendingFingerprintHex = String(d.fingerprintHex || "")
        root.pendingUrl = resUrl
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
    onExited: function(code) {
      pasteWatchdog.stop()
      var raw = pasteProc.buf
      pasteProc.buf = ""
      var d = null
      try { d = JSON.parse(raw || "{}") } catch (e) {}
      if (code === 0 && d && d.ok && d.token) {
        panel.applyPastedToken(String(d.token))
      } else if (d && d.error) {
        root._showToast(String(d.error), true)
      } else {
        root._showToast(strings.t("error.requestFailed"), true)
      }
    }
  }

  Process {
    id: saveProc
    property string buf: ""
    property string payload: ""
    property int reqEpoch: -1
    onStarted: {
      if (stdinEnabled && payload) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    stdout: SplitParser { onRead: function(line) { saveProc.buf += line } }
    onExited: function() {
      saveWatchdog.stop()
      root.savingConfig = false
      var raw = saveProc.buf
      saveProc.buf = ""
      if (saveProc.reqEpoch !== root.configEpoch) return
      try {
        var d = JSON.parse(raw || "{}")
        if (d && d.ok) {
          root.configEpoch++
          root.pollSuppressed = false
          var changedInst = String(d.activeInstanceId || "") !== root.activeInstanceId
          if (changedInst) root._clearEntityState()
          root.configured = true
          root.connected = true
          root.activeInstanceId = String(d.activeInstanceId || "")
          root.activeInstanceName = String(d.activeInstanceName || "")
          root.baseUrl = String(d.baseUrl || "")
          root.instancesList = d.instances || []
          root.tlsUntrusted = false
          root.pendingInstanceId = ""
          root.pendingFingerprint = ""
          root.pendingFingerprintHex = ""
          root.lastError = ""
          var label = String(d.savedName || root.activeInstanceName || root.baseUrl)
          if (d.renamedOnly) {
            root._showToast(strings.t("toast.renamed").arg(label), false)
            panel.onConfigSaved()
          } else {
            root._showToast(label ? strings.t("toast.connectedNamed").arg(label) : strings.t("toast.connected"), false)
            panel.onConfigSaved()
            root.refreshSnapshot()
          }
        } else if (d && d.tlsUntrusted) {
          root.tlsUntrusted = true
          root.pendingInstanceId = String(d.instanceId || "")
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
    id: selectProc
    property string buf: ""
    property int reqEpoch: -1
    stdout: SplitParser { onRead: function(line) { selectProc.buf += line } }
    onExited: function(code) {
      root.switchingInstance = false
      var raw = selectProc.buf
      selectProc.buf = ""
      if (selectProc.reqEpoch !== root.configEpoch) return
      var d = null
      try { d = JSON.parse(raw || "{}") } catch (e) {}
      if (code === 0 && d && d.ok) {
        root.configEpoch++
        root.pollSuppressed = false
        root.configured = true
        root.activeInstanceId = String(d.activeInstanceId || "")
        root.activeInstanceName = String(d.activeInstanceName || "")
        root.baseUrl = String(d.baseUrl || "")
        root.instancesList = d.instances || []
        root.lastError = ""
        root._showToast(strings.t("toast.switched").arg(root.activeInstanceName || root.baseUrl), false)
        root.refreshSnapshot()
      } else {
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: removeProc
    property string buf: ""
    property int reqEpoch: -1
    stdout: SplitParser { onRead: function(line) { removeProc.buf += line } }
    onExited: function(code) {
      var raw = removeProc.buf
      removeProc.buf = ""
      if (removeProc.reqEpoch !== root.configEpoch) return
      var d = null
      try { d = JSON.parse(raw || "{}") } catch (e) {}
      if (code === 0 && d && d.ok) {
        root.configEpoch++
        root.pollSuppressed = false
        root._clearEntityState()
        root.configured = Boolean(d.configured)
        root.activeInstanceId = String(d.activeInstanceId || "")
        root.activeInstanceName = String(d.activeInstanceName || "")
        root.baseUrl = String(d.baseUrl || "")
        root.instancesList = d.instances || []
        root.lastError = ""
        panel.clearTokenInput()
        root._showToast(root.configured ? strings.t("toast.removed") : strings.t("toast.disconnected"), false)
        if (root.configured) root.refreshSnapshot()
      } else {
        root.pollSuppressed = true
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: clearProc
    property string buf: ""
    property int reqEpoch: -1
    stdout: SplitParser { onRead: function(line) { clearProc.buf += line } }
    onExited: function(code) {
      var raw = clearProc.buf
      clearProc.buf = ""
      if (clearProc.reqEpoch !== root.configEpoch) return
      var d = null
      try { d = JSON.parse(raw || "{}") } catch (e) {}
      if (code === 0 && d && d.ok) {
        root.configEpoch++
        root.pollSuppressed = false
        root._clearEntityState()
        root.configured = false
        root.activeInstanceId = ""
        root.activeInstanceName = ""
        root.baseUrl = ""
        root.instancesList = []
        root.lastError = ""
        panel.clearTokenInput()
        root._showToast(strings.t("toast.disconnected"), false)
      } else {
        root.pollSuppressed = true
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: svcProc
    property string buf: ""
    property string payload: ""
    property int reqEpoch: -1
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
    onExited: function(code) {
      svcWatchdog.stop()
      var raw = svcProc.buf
      svcProc.buf = ""
      if (svcProc.reqEpoch !== root.configEpoch) return
      try {
        var d = JSON.parse(raw || "{}")
        if (code === 0 && d && d.ok) {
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
    }, root.effectiveActiveInstanceName)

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
      activeInstanceId: root.effectiveActiveInstanceId
      activeInstanceName: root.effectiveActiveInstanceName
      baseUrl: root.effectiveBaseUrl
      instancesList: root.effectiveInstances
      readOnlyMode: root.readOnlyMode
      tlsUntrusted: root.tlsUntrusted
      pendingInstanceId: root.pendingInstanceId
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
      switchingInstance: root.switchingInstance
      mutatingConfig: root.mutatingConfig
      scanningHa: root.scanningHa
      scanDone: root.scanDone
      discoveredServers: root.discoveredServers
      toastText: root.toastText
      toastIsError: root.toastIsError

      onTabSelected: function(tab) { root.activeTab = tab }
      onCloseRequested: root.close()
      onRefreshRequested: root.refreshSnapshot()
      onDiscoverRequested: root.discoverServers()
      onPasteTokenRequested: root.pasteTokenFromClipboard()
      onSaveConfigRequested: function(eid, nm, u, t, p, addNew) { root.saveConfig(eid, nm, u, t, p, addNew) }
      onSelectInstanceRequested: function(iid) { root.selectInstance(iid) }
      onRemoveInstanceRequested: function(iid) { root.removeInstance(iid) }
      onClearConfigRequested: root.clearConfig()
      onCallServiceRequested: function(iid, bu, dom, svc, eid, lbl, extra) { root.callService(iid, bu, dom, svc, eid, lbl, extra) }
      onToggleFavoriteRequested: function(eid) { root.toggleFavorite(eid) }
      onOpenHaWebRequested: function(sfx) { root.openHaWeb(sfx) }
    }
  }
}
