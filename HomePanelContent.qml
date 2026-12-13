import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "HomeModel.js" as Model

// 4-tab Home Assistant cockpit hosted inside KeyboardPanel:
//   1. Favorites — pinned lights (with inline brightness bar), switches, guarded locks, scenes
//   2. Devices   — searchable Lights/Switches/Fans/Locks/Covers + 2-click All Lights Off
//   3. Sensors   — thermostats (- / + target temp) + live temperature/humidity/power/door sensors
//   4. Scenes    — 1-click Home Assistant Scenes & Scripts + inline connection setup
Item {
  id: popup

  required property var strings
  property bool open: false
  property string activeTab: "favorites"
  property bool configured: false
  property bool connected: false
  property string activeInstanceId: ""
  property string activeInstanceName: ""
  property string baseUrl: ""
  property var instancesList: []
  property bool readOnlyMode: false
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
  property string favoritesCsv: ""

  property bool loadingSnapshot: false
  property bool savingConfig: false
  property bool switchingInstance: false
  property bool mutatingConfig: false
  property bool scanningHa: false
  property bool scanDone: false
  property var discoveredServers: []
  property string toastText: ""
  property bool toastIsError: false

  // Local view state
  property string searchQuery: ""
  property string sceneSearchQuery: ""
  property string domainFilter: "all"
  property string expandedLightId: ""
  property bool masterColorOpen: false
  property bool showSetup: false
  property bool showGuide: false
  property bool addingInstance: false
  property string editingInstanceId: ""
  property string editingInstanceName: ""
  property string prePinUrl: ""
  property string prePinHex: ""
  property string armedKey: ""

  signal tabSelected(string tab)
  signal closeRequested()
  signal refreshRequested()
  signal discoverRequested()
  signal pasteTokenRequested()
  signal saveConfigRequested(string editId, string nameVal, string urlVal, string tokenVal, string pinHex, bool addNew)
  signal selectInstanceRequested(string instanceId)
  signal removeInstanceRequested(string instanceId)
  signal clearConfigRequested()
  signal callServiceRequested(string instanceId, string baseUrl, string domain, string service, string entityId, string label, var extra)
  signal toggleFavoriteRequested(string entityId)
  signal openHaWebRequested(string pathSuffix)

  implicitWidth: Style.space(544)
  implicitHeight: mainCol.implicitHeight
  readonly property alias defaultFocusTarget: keySink

  readonly property color fg: Commons.Color.popups.text
  readonly property color muted: Commons.Color.muted
  readonly property color accent: Commons.Color.accent
  readonly property color warnCol: Commons.Color.warning
  readonly property color critCol: Commons.Color.urgent
  readonly property color okCol: "#34d399"
  readonly property color cardBg: Qt.rgba(fg.r, fg.g, fg.b, 0.04)
  readonly property color cardBorder: Qt.rgba(fg.r, fg.g, fg.b, 0.11)
  readonly property color inputBg: Qt.rgba(fg.r, fg.g, fg.b, 0.06)

  readonly property bool setupVisible: showSetup || !configured || tlsUntrusted
  readonly property var favoriteItems: Model.collectFavorites(devicesList, scenesList, sensorsList, favoritesCsv)
  readonly property var filteredDevices: Model.filterDevices(devicesList, searchQuery, domainFilter)
  readonly property var filteredScenes: Model.filterScenes(scenesList, sceneSearchQuery)
  readonly property var activeDimmableIds: Model.activeDimmableLightIds(devicesList)
  readonly property var activeColorIds: Model.activeColorLightIds(devicesList)
  readonly property var activeColorTempIds: Model.activeColorTempLightIds(devicesList)
  readonly property int avgActiveBrightness: Model.averageActiveBrightness(devicesList)

  function _cardRadius() {
    var cr = Style.cornerRadius
    if (cr <= 0) return Style.space(4)
    return Math.min(cr, Style.space(8))
  }

  function _armAction(key, callback) {
    if (armedKey === key) {
      armedKey = ""
      armTimer.stop()
      callback()
    } else {
      armedKey = key
      armTimer.restart()
    }
  }

  function _emitService(domain, service, entityId, label, extra) {
    popup.callServiceRequested(popup.activeInstanceId, popup.baseUrl, domain, service, entityId, label, extra)
  }

  function _toggleDevice(dev) {
    if (!dev || popup.readOnlyMode) return
    var res = Model.resolveArmedAction(popup.armedKey, dev, popup.activeInstanceId, popup.baseUrl)
    if (res.guarded) {
      if (res.match && res.action) {
        popup.armedKey = ""
        armTimer.stop()
        popup._emitService(res.action.domain, res.action.service, dev.entityId, dev.name, null)
      } else {
        popup.armedKey = res.nextKey
        armTimer.restart()
      }
      return
    }
    popup._emitService(dev.domain, "toggle", dev.entityId, dev.name, null)
  }

  function _confirmLabel(dev) {
    var act = Model.guardedActionForDevice(dev, popup.activeInstanceId, popup.baseUrl)
    return act ? strings.t(act.labelKey) : strings.t("action.confirm")
  }

  function _stateLabel(dev) {
    if (!dev) return ""
    if (dev.domain === "lock") return dev.state === "locked" ? strings.t("devices.locked") : strings.t("devices.unlocked")
    if (dev.domain === "cover") return dev.isOn ? strings.t("devices.open") : strings.t("devices.closed")
    if (dev.isOn && dev.dimmable && Number(dev.brightnessPct) > 0) return dev.brightnessPct + "%"
    return dev.isOn ? strings.t("devices.on") : strings.t("devices.off")
  }

  function applyPastedToken(val) {
    haTokenInput.text = String(val || "").slice(0, 1024)
  }

  function clearTokenInput() {
    haTokenInput.text = ""
  }

  function _beginAddInstance() {
    addingInstance = true
    editingInstanceId = ""
    editingInstanceName = ""
    haNameInput.text = ""
    haUrlInput.text = ""
    haTokenInput.text = ""
    prePinUrl = ""
    prePinHex = ""
    haNameInput.forceActiveFocus()
  }

  function _beginEditInstance(inst, focusName) {
    if (!inst) return
    addingInstance = false
    editingInstanceId = String(inst.id || "")
    editingInstanceName = String(inst.name || inst.baseUrl || "")
    haNameInput.text = String(inst.name || "")
    haUrlInput.text = String(inst.baseUrl || "")
    haTokenInput.text = ""
    prePinUrl = ""
    prePinHex = ""
    if (focusName) {
      haNameInput.forceActiveFocus()
      haNameInput.selectAll()
    }
  }

  function _submitConfigForm() {
    if (popup.mutatingConfig) return
    var u = haUrlInput.text.trim()
    var pin = (popup.prePinHex && u === popup.prePinUrl) ? popup.prePinHex : ""
    popup.saveConfigRequested(
      popup.addingInstance ? "" : popup.editingInstanceId,
      haNameInput.text.trim(),
      u,
      haTokenInput.text.trim(),
      pin,
      popup.addingInstance
    )
  }

  function _loadActiveIntoForm() {
    var list = Model.toArray(popup.instancesList)
    for (var i = 0; i < list.length; i++) {
      if (list[i] && list[i].id === popup.activeInstanceId) {
        _beginEditInstance(list[i], false)
        return
      }
    }
    if (popup.baseUrl) {
      addingInstance = false
      editingInstanceId = popup.activeInstanceId
      editingInstanceName = popup.activeInstanceName || popup.baseUrl
      haNameInput.text = popup.activeInstanceName
      haUrlInput.text = popup.baseUrl
      haTokenInput.text = ""
    } else {
      _beginAddInstance()
    }
  }

  function onConfigSaved() {
    showSetup = false
    addingInstance = false
    editingInstanceId = ""
    editingInstanceName = ""
    prePinUrl = ""
    prePinHex = ""
    haTokenInput.text = ""
  }

  function _lightTintColor(dev) {
    var hex = Model.lightDisplayColorHex(dev)
    return hex ? hex : popup.accent
  }

  function _toggleLightTray(entityId) {
    var id = String(entityId || "")
    popup.expandedLightId = (popup.expandedLightId === id) ? "" : id
  }

  function _applyLightTemp(dev, preset) {
    if (!dev || !preset) return
    if (dev.supportsColorTemp) {
      var kv = Model.clampKelvinForLight(dev, preset.kelvin)
      popup._emitService("light", "turn_on", dev.entityId, dev.name, { colorTempKelvin: kv })
    } else if (dev.supportsColor) {
      popup._emitService("light", "turn_on", dev.entityId, dev.name, { rgbColor: preset.rgb })
    }
  }

  function _applyMasterTemp(preset) {
    if (!preset) return
    var ctIds = popup.activeColorTempIds
    if (ctIds && ctIds.length > 0) {
      popup._emitService("light", "turn_on", ctIds[0], strings.t("devices.activeLights").arg(ctIds.length), { colorTempKelvin: preset.kelvin, entityIds: ctIds })
      return
    }
    var cIds = popup.activeColorIds
    if (cIds && cIds.length > 0) {
      popup._emitService("light", "turn_on", cIds[0], strings.t("devices.activeLights").arg(cIds.length), { rgbColor: preset.rgb, entityIds: cIds })
    }
  }

  function _applyLightMood(dev, mood) {
    if (!dev || !mood) return
    var payload = Model.buildMoodPayload(dev, mood)
    if (!payload) return
    popup._emitService("light", "turn_on", dev.entityId, dev.name + " · " + strings.t(mood.labelKey), payload)
  }

  function _applyMasterMood(mood) {
    if (!mood) return
    var bp = Math.max(1, Math.min(100, Math.round(Number(mood.brightnessPct) || 60)))
    var cIds = popup.activeColorIds
    var ctIds = popup.activeColorTempIds
    var dIds = popup.activeDimmableIds
    var lbl = strings.t(mood.labelKey)
    if (mood.preferRgb && cIds && cIds.length > 0) {
      popup._emitService("light", "turn_on", cIds[0], strings.t("devices.activeLights").arg(cIds.length) + " · " + lbl, { brightnessPct: bp, rgbColor: mood.rgb, entityIds: cIds })
    } else if (ctIds && ctIds.length > 0) {
      popup._emitService("light", "turn_on", ctIds[0], strings.t("devices.activeLights").arg(ctIds.length) + " · " + lbl, { brightnessPct: bp, colorTempKelvin: mood.kelvin, entityIds: ctIds })
    } else if (cIds && cIds.length > 0) {
      popup._emitService("light", "turn_on", cIds[0], strings.t("devices.activeLights").arg(cIds.length) + " · " + lbl, { brightnessPct: bp, rgbColor: mood.rgb, entityIds: cIds })
    } else if (dIds && dIds.length > 0) {
      popup._emitService("light", "turn_on", dIds[0], strings.t("devices.activeLights").arg(dIds.length) + " · " + lbl, { brightnessPct: bp, entityIds: dIds })
    }
  }

  function _applyLightEffect(dev, effectName) {
    if (!dev || !effectName) return
    var targets = Model.effectTargetIdsForLight(dev, popup.devicesList, effectName)
    if (!targets || targets.length === 0) return
    if (targets.length === 1) {
      var targetName = dev.name
      if (targets[0] !== dev.entityId) {
        var ds = Model.toArray(popup.devicesList)
        for (var i = 0; i < ds.length; i++) {
          if (ds[i] && ds[i].entityId === targets[0] && ds[i].name) {
            targetName = ds[i].name
            break
          }
        }
      }
      popup._emitService("light", "turn_on", targets[0], targetName + " · " + effectName, { effect: effectName })
    } else {
      popup._emitService("light", "turn_on", targets[0], dev.name + " · " + effectName, { effect: effectName, entityIds: targets })
    }
  }

  onActiveInstanceIdChanged: { armedKey = ""; expandedLightId = ""; masterColorOpen = false; armTimer.stop() }
  onBaseUrlChanged: { armedKey = ""; expandedLightId = ""; masterColorOpen = false; armTimer.stop() }
  onActiveTabChanged: { armedKey = ""; expandedLightId = ""; masterColorOpen = false; armTimer.stop() }

  onDevicesListChanged: {
    if (armedKey && !Model.isArmedKeyValidForDevices(armedKey, devicesList, activeInstanceId, baseUrl)) {
      armedKey = ""
      armTimer.stop()
    }
  }

  Timer {
    id: armTimer
    interval: 4500
    onTriggered: popup.armedKey = ""
  }

  // Reusable expandable Color, White Temp, Effects & Matching Scenes tray for any light or light group
  Component {
    id: lightColorTrayComp
    Column {
      id: trayCol
      readonly property var dev: parent ? parent.targetDev : null
      readonly property var effectsArr: dev ? Model.toArray(dev.effects) : []
      readonly property int effectMembers: dev ? Model.effectSupportingMemberCount(dev, popup.devicesList) : 0
      readonly property bool partialGroupEffects: Boolean(dev && dev.isGroup && effectMembers > 0 && Number(dev.memberCount) > effectMembers)
      readonly property var matchedScenes: dev ? Model.matchingScenesForLight(dev, popup.scenesList) : []
      readonly property bool canColor: Boolean(dev && dev.supportsColor)
      readonly property bool canTemp: Boolean(dev && (dev.supportsColorTemp || dev.supportsColor))
      readonly property string curHex: dev ? String(dev.rgbHex || "").toLowerCase() : ""
      readonly property int curKelvin: dev ? (Number(dev.colorTempKelvin) || 0) : 0
      readonly property string curEffect: dev ? String(dev.effect || "") : ""
      width: parent ? parent.width : 0
      spacing: Style.space(6)

      Rectangle {
        width: parent.width
        height: Style.spacing.hairline
        color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
      }

      // 1. RGB Color Presets + Clickable Full-Spectrum Hue Bar
      RowLayout {
        visible: trayCol.canColor
        width: parent.width
        spacing: Style.space(6)

        Row {
          spacing: Style.space(4)
          Repeater {
            model: Model.COLOR_PRESETS
            delegate: Rectangle {
              id: cDot
              required property var modelData
              readonly property bool selected: trayCol.curHex === String(modelData.hex).toLowerCase()
              width: Style.space(16)
              height: Style.space(16)
              radius: width / 2
              color: modelData.hex
              border.width: selected ? 2 : Style.spacing.hairline
              border.color: selected ? popup.fg : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.30)
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: if (trayCol.dev) popup._emitService("light", "turn_on", trayCol.dev.entityId, trayCol.dev.name, { rgbColor: cDot.modelData.rgb })
              }
            }
          }
        }

        Rectangle {
          Layout.fillWidth: true
          implicitHeight: Style.space(13)
          radius: height / 2
          border.width: Style.spacing.hairline
          border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.28)
          gradient: Gradient {
            orientation: Gradient.Horizontal
            GradientStop { position: 0.00; color: "#ff0000" }
            GradientStop { position: 0.17; color: "#ffff00" }
            GradientStop { position: 0.33; color: "#00ff00" }
            GradientStop { position: 0.50; color: "#00ffff" }
            GradientStop { position: 0.67; color: "#0000ff" }
            GradientStop { position: 0.83; color: "#ff00ff" }
            GradientStop { position: 1.00; color: "#ff0000" }
          }
          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: function(mouse) {
              if (!trayCol.dev) return
              var frac = Math.max(0, Math.min(1, mouse.x / Math.max(1, parent.width)))
              popup._emitService("light", "turn_on", trayCol.dev.entityId, trayCol.dev.name, { rgbColor: Model.hueFractionToRgb(frac) })
            }
          }
        }
      }

      // 2. White Temperature Presets (Candle / Warm / Neutral / Cool)
      RowLayout {
        visible: trayCol.canTemp
        width: parent.width
        spacing: Style.space(5)

        PlainText {
          text: strings.t("lights.whiteTemp")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(8, Style.font.caption - 2)
        }

        Row {
          Layout.fillWidth: true
          spacing: Style.space(4)
          Repeater {
            model: Model.TEMP_PRESETS
            delegate: Rectangle {
              id: tChip
              required property var modelData
              readonly property bool selected: trayCol.curKelvin > 0 && Math.abs(trayCol.curKelvin - modelData.kelvin) <= 280
              radius: Style.space(3)
              color: selected
                ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24)
                : (tChipHov.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05))
              border.width: Style.spacing.hairline
              border.color: selected ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.12)
              implicitWidth: tChipRow.implicitWidth + Style.space(10)
              implicitHeight: Style.space(19)
              HoverHandler { id: tChipHov }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup._applyLightTemp(trayCol.dev, tChip.modelData)
              }
              Row {
                id: tChipRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                Rectangle { width: Style.space(7); height: Style.space(7); radius: width / 2; color: tChip.modelData.hex; anchors.verticalCenter: parent.verticalCenter }
                PlainText { text: strings.t(tChip.modelData.labelKey); color: tChip.selected ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); font.bold: tChip.selected; anchors.verticalCenter: parent.verticalCenter }
              }
            }
          }
        }
      }

      // 2b. Built-in 1-click Lighting Moods (sets color/temp + brightness for any color/tunable light or group)
      RowLayout {
        visible: trayCol.canTemp || trayCol.canColor
        width: parent.width
        spacing: Style.space(5)

        PlainText {
          text: strings.t("lights.moods")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(8, Style.font.caption - 2)
        }

        Flow {
          Layout.fillWidth: true
          spacing: Style.space(4)
          Repeater {
            model: Model.MOOD_PRESETS
            delegate: Rectangle {
              id: mChip
              required property var modelData
              radius: Style.space(3)
              color: mHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.20) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05)
              border.width: Style.spacing.hairline
              border.color: mHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.50) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.12)
              implicitWidth: mChipRow.implicitWidth + Style.space(10)
              implicitHeight: Style.space(19)
              HoverHandler { id: mHov }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup._applyLightMood(trayCol.dev, mChip.modelData)
              }
              Row {
                id: mChipRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                Rectangle { width: Style.space(7); height: Style.space(7); radius: width / 2; color: mChip.modelData.hex; anchors.verticalCenter: parent.verticalCenter }
                PlainText { text: strings.t(mChip.modelData.labelKey); color: mHov.hovered ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); anchors.verticalCenter: parent.verticalCenter }
              }
            }
          }
        }
      }

      // 3. Built-in Light Effects (Hue / WLED / Wiz / LIFX / Govee effect_list; smart-routed on mixed groups)
      Column {
        visible: trayCol.effectsArr.length > 0
        width: parent.width
        spacing: Style.space(3)

        PlainText {
          text: trayCol.partialGroupEffects
            ? strings.t("lights.effectsPartial").arg(trayCol.effectMembers).arg(Number(trayCol.dev.memberCount) || 0)
            : strings.t("lights.effects")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(8, Style.font.caption - 2)
        }

        Flow {
          width: parent.width
          spacing: Style.space(4)
          Repeater {
            model: trayCol.effectsArr.slice(0, 12)
            delegate: Rectangle {
              id: efChip
              required property string modelData
              readonly property bool selected: trayCol.curEffect.length > 0 && trayCol.curEffect === modelData
              radius: Style.space(3)
              color: selected
                ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24)
                : (efHov.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05))
              border.width: Style.spacing.hairline
              border.color: selected ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.12)
              implicitWidth: efTxt.implicitWidth + Style.space(10)
              implicitHeight: Style.space(18)
              HoverHandler { id: efHov }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup._applyLightEffect(trayCol.dev, efChip.modelData)
              }
              PlainText {
                id: efTxt
                anchors.centerIn: parent
                text: efChip.modelData
                color: efChip.selected ? popup.fg : popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
                font.bold: efChip.selected
              }
            }
          }
        }
      }

      // 4. Matching Home Assistant Light Scenes + Quick jump to All Scenes
      Column {
        visible: trayCol.matchedScenes.length > 0 || Model.toArray(popup.scenesList).length > 0
        width: parent.width
        spacing: Style.space(3)

        RowLayout {
          width: parent.width
          PlainText {
            visible: trayCol.matchedScenes.length > 0
            text: strings.t("lights.scenes")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(8, Style.font.caption - 2)
          }
          Item { Layout.fillWidth: true }
          Rectangle {
            visible: Model.toArray(popup.scenesList).length > 0
            radius: Style.space(3)
            color: allScHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.18) : "transparent"
            implicitWidth: allScTxt.implicitWidth + Style.space(8)
            implicitHeight: Style.space(16)
            HoverHandler { id: allScHov }
            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: popup.tabSelected("scenes")
            }
            PlainText {
              id: allScTxt
              anchors.centerIn: parent
              text: strings.t("lights.allScenes") + " →"
              color: popup.accent
              font.family: Style.font.family
              font.pixelSize: Math.max(8, Style.font.caption - 2)
            }
          }
        }

        Flow {
          visible: trayCol.matchedScenes.length > 0
          width: parent.width
          spacing: Style.space(4)
          Repeater {
            model: trayCol.matchedScenes
            delegate: Rectangle {
              id: msChip
              required property var modelData
              radius: Style.space(3)
              color: msHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.10)
              border.width: Style.spacing.hairline
              border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.38)
              implicitWidth: msRow.implicitWidth + Style.space(10)
              implicitHeight: Style.space(19)
              HoverHandler { id: msHov }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup._emitService("scene", "turn_on", msChip.modelData.entityId, msChip.modelData.name, null)
              }
              Row {
                id: msRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                PlainText { text: "󰁨"; color: popup.accent; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); anchors.verticalCenter: parent.verticalCenter }
                PlainText { text: msChip.modelData.name; color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); anchors.verticalCenter: parent.verticalCenter }
              }
            }
          }
        }
      }
    }
  }

  onOpenChanged: {
    if (open) {
      keySink.forceActiveFocus()
      if (!configured && !haUrlInput.text.trim() && baseUrl) haUrlInput.text = baseUrl
    } else {
      armedKey = ""
      expandedLightId = ""
      masterColorOpen = false
      armTimer.stop()
    }
  }

  Item {
    id: keySink
    focus: true
    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Escape) {
        if (popup.showSetup && popup.configured) popup.showSetup = false
        else if (popup.armedKey) popup.armedKey = ""
        else popup.closeRequested()
        event.accepted = true
        return
      }
      if (searchInput.activeFocus || sceneSearchInput.activeFocus || haNameInput.activeFocus || haUrlInput.activeFocus || haTokenInput.activeFocus) return
      if (event.key === Qt.Key_R) { popup.refreshRequested(); event.accepted = true }
      else if (event.key === Qt.Key_1) { popup.tabSelected("favorites"); event.accepted = true }
      else if (event.key === Qt.Key_2) { popup.tabSelected("devices"); event.accepted = true }
      else if (event.key === Qt.Key_3) { popup.tabSelected("climate"); event.accepted = true }
      else if (event.key === Qt.Key_4) { popup.tabSelected("scenes"); event.accepted = true }
    }
  }

  Column {
    id: mainCol
    width: parent.width
    spacing: Style.space(8)

    // ===================== HEADER =====================
    RowLayout {
      width: parent.width
      spacing: Style.space(7)

      HomeLensIcon {
        Layout.preferredWidth: Style.space(18)
        Layout.preferredHeight: Style.space(18)
        iconColor: popup.accent
        Layout.alignment: Qt.AlignVCenter
      }

      Column {
        Layout.fillWidth: true
        Layout.minimumWidth: Style.space(90)
        spacing: 1
        Layout.alignment: Qt.AlignVCenter

        PlainText {
          width: parent.width
          elide: Text.ElideRight
          text: strings.t("plugin.name")
          color: popup.fg
          font.family: Style.font.family
          font.pixelSize: Style.font.subtitle
          font.bold: true
        }

        PlainText {
          width: parent.width
          elide: Text.ElideRight
          text: {
            if (!popup.configured) return strings.t("header.notConfigured")
            var prefix = popup.activeInstanceName ? (popup.activeInstanceName + " · ") : ""
            if (!popup.connected) return prefix + strings.t("header.offline")
            return prefix + strings.t("header.subtitle")
              .arg(Number(popup.summaryInfo.lightsOn) || 0)
              .arg(Number(popup.summaryInfo.lightsTotal) || 0)
              .arg(Number(popup.summaryInfo.devicesTotal) || 0)
          }
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
        }
      }

      Rectangle {
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        implicitWidth: tabRow.implicitWidth + Style.space(6)
        implicitHeight: Style.space(26)

        Row {
          id: tabRow
          anchors.centerIn: parent
          spacing: Style.space(2)
          Repeater {
            model: [
              { id: "favorites", icon: "󰓎", label: strings.t("tab.favorites") },
              { id: "devices",   icon: "󰌵", label: strings.t("tab.devices") },
              { id: "climate",   icon: "󰔏", label: strings.t("tab.climate") },
              { id: "scenes",    icon: "󰁨", label: strings.t("tab.scenes") }
            ]
            delegate: Rectangle {
              id: tBtn
              required property var modelData
              readonly property bool active: popup.activeTab === modelData.id && !popup.setupVisible
              radius: Math.max(2, popup._cardRadius() - 2)
              color: active ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24) : (tHover.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08) : "transparent")
              implicitWidth: tIn.implicitWidth + Style.space(10)
              implicitHeight: Style.space(20)
              HoverHandler { id: tHover }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                  popup.showSetup = false
                  popup.tabSelected(tBtn.modelData.id)
                }
              }
              Row {
                id: tIn
                anchors.centerIn: parent
                spacing: Style.space(4)
                PlainText { text: tBtn.modelData.icon; color: tBtn.active ? popup.accent : popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); anchors.verticalCenter: parent.verticalCenter }
                PlainText { text: tBtn.modelData.label; color: tBtn.active ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: tBtn.active; anchors.verticalCenter: parent.verticalCenter }
              }
            }
          }
        }
      }

      Button {
        iconText: "󰑐"
        iconSize: Style.font.bodySmall
        tooltipText: Model.neutralizeMarkup(strings.t("action.refresh"), 48)
        horizontalPadding: Style.space(4)
        verticalPadding: Style.space(4)
        foreground: popup.loadingSnapshot ? popup.accent : popup.muted
        onClicked: popup.refreshRequested()
      }

      Button {
        visible: popup.baseUrl.length > 0
        iconText: "󰖟"
        iconSize: Style.font.bodySmall
        tooltipText: Model.neutralizeMarkup(strings.t("action.openHa"), 48)
        horizontalPadding: Style.space(4)
        verticalPadding: Style.space(4)
        foreground: popup.muted
        onClicked: popup.openHaWebRequested("/")
      }

      Button {
        iconText: "󰌋"
        iconSize: Style.font.bodySmall
        tooltipText: Model.neutralizeMarkup(strings.t("action.setup"), 48)
        horizontalPadding: Style.space(4)
        verticalPadding: Style.space(4)
        foreground: popup.setupVisible ? popup.accent : (popup.connected ? popup.okCol : popup.muted)
        onClicked: {
          popup.showSetup = !popup.showSetup
          if (popup.showSetup) popup._loadActiveIntoForm()
        }
      }
    }

    // ===================== MULTI-INSTANCE QUICK SWITCHER BAR =====================
    RowLayout {
      visible: !popup.setupVisible && Model.toArray(popup.instancesList).length > 1
      width: parent.width
      spacing: Style.space(5)

      PlainText {
        text: "󰋜"
        color: popup.muted
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
        Layout.alignment: Qt.AlignVCenter
      }

      Flow {
        Layout.fillWidth: true
        spacing: Style.space(4)

        Repeater {
          model: Model.toArray(popup.instancesList)
          delegate: Rectangle {
            id: instPill
            required property var modelData
            readonly property bool isActive: modelData.id === popup.activeInstanceId
            radius: Math.max(2, popup._cardRadius() - 2)
            color: isActive
              ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22)
              : (instPillHov.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08) : popup.cardBg)
            border.width: Style.spacing.hairline
            border.color: isActive ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55) : popup.cardBorder
            implicitWidth: instPillRow.implicitWidth + Style.space(12)
            implicitHeight: Style.space(22)

            HoverHandler { id: instPillHov }
            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              enabled: !popup.mutatingConfig && !instPill.isActive
              onClicked: popup.selectInstanceRequested(instPill.modelData.id)
            }

            Row {
              id: instPillRow
              anchors.centerIn: parent
              spacing: Style.space(5)
              Rectangle {
                width: Style.space(6)
                height: Style.space(6)
                radius: height / 2
                color: instPill.isActive ? (popup.connected ? popup.okCol : popup.warnCol) : popup.muted
                anchors.verticalCenter: parent.verticalCenter
              }
              PlainText {
                text: instPill.modelData.name
                color: instPill.isActive ? popup.fg : popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
                font.bold: instPill.isActive
                anchors.verticalCenter: parent.verticalCenter
              }
            }
          }
        }
      }

      Button {
        text: "+"
        fontSize: Style.font.caption
        tooltipText: Model.neutralizeMarkup(strings.t("setup.addInstance"), 48)
        bordered: true
        horizontalPadding: Style.space(6)
        verticalPadding: Style.space(1)
        foreground: popup.muted
        accent: popup.accent
        onClicked: {
          popup.showSetup = true
          popup._beginAddInstance()
        }
      }
    }

    // Toast / Error Banner
    Rectangle {
      visible: popup.toastText.length > 0 || (popup.lastError.length > 0 && !popup.setupVisible)
      width: parent.width
      implicitHeight: visible ? Style.space(26) : 0
      radius: popup._cardRadius()
      color: (popup.toastText ? popup.toastIsError : true)
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.16)
        : Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.14)
      border.width: Style.spacing.hairline
      border.color: (popup.toastText ? popup.toastIsError : true)
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.45)
        : Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.40)

      PlainText {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.leftMargin: Style.space(10)
        anchors.rightMargin: Style.space(10)
        elide: Text.ElideRight
        text: popup.toastText || popup.lastError
        color: (popup.toastText ? popup.toastIsError : true) ? popup.critCol : popup.fg
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }

    // ===================== SETUP / CONNECTION CARD =====================
    Rectangle {
      visible: popup.setupVisible
      width: parent.width
      implicitHeight: visible ? setupCol.implicitHeight + Style.space(18) : 0
      radius: popup._cardRadius()
      color: popup.cardBg
      border.width: Style.spacing.hairline
      border.color: popup.tlsUntrusted ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.65) : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)

      Column {
        id: setupCol
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Style.space(9)
        spacing: Style.space(7)

        RowLayout {
          width: parent.width
          PlainText {
            text: popup.addingInstance || !popup.configured ? strings.t("setup.addInstance") : strings.t("setup.title")
            color: popup.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
            font.bold: true
            Layout.fillWidth: true
          }
          Button {
            text: popup.scanningHa ? strings.t("action.scanning") : strings.t("action.scan")
            iconText: "󰍉"
            fontSize: Math.max(9, Style.font.caption - 1)
            iconSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(7)
            verticalPadding: Style.space(2)
            foreground: popup.fg
            accent: popup.accent
            onClicked: popup.discoverRequested()
          }
          Button {
            text: strings.t("action.howToToken")
            iconText: "󰋗"
            fontSize: Math.max(9, Style.font.caption - 1)
            iconSize: Style.font.caption
            horizontalPadding: Style.space(6)
            verticalPadding: Style.space(2)
            foreground: popup.showGuide ? popup.accent : popup.muted
            onClicked: popup.showGuide = !popup.showGuide
          }
        }

        // Saved Home Assistant Instances manager (switch, edit, add, remove)
        Column {
          visible: Model.toArray(popup.instancesList).length > 0
          width: parent.width
          spacing: Style.space(4)

          RowLayout {
            width: parent.width
            PlainText {
              text: strings.t("setup.savedInstances")
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
              Layout.fillWidth: true
            }
            Button {
              text: strings.t("setup.addInstance")
              iconText: "+"
              fontSize: Math.max(9, Style.font.caption - 1)
              bordered: true
              horizontalPadding: Style.space(7)
              verticalPadding: Style.space(1)
              foreground: popup.addingInstance ? popup.accent : popup.fg
              accent: popup.accent
              onClicked: popup._beginAddInstance()
            }
          }

          Repeater {
            model: Model.toArray(popup.instancesList)
            delegate: Rectangle {
              id: instRow
              required property var modelData
              readonly property bool isActive: modelData.id === popup.activeInstanceId
              readonly property string remKey: Model.removeInstanceConfirmKey(modelData.id)
              readonly property bool remArmed: Boolean(remKey && popup.armedKey === remKey)
              width: parent.width
              height: Style.space(32)
              radius: Style.space(4)
              color: isActive ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.12) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.03)
              border.width: Style.spacing.hairline
              border.color: isActive ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45) : popup.cardBorder

              RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(6)
                spacing: Style.space(6)

                Rectangle {
                  width: Style.space(6)
                  height: Style.space(6)
                  radius: height / 2
                  color: instRow.isActive ? popup.okCol : popup.muted
                }

                Column {
                  Layout.fillWidth: true
                  spacing: 0
                  PlainText { width: parent.width; elide: Text.ElideRight; text: instRow.modelData.name; color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: instRow.isActive }
                  PlainText { width: parent.width; elide: Text.ElideRight; text: instRow.modelData.baseUrl; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
                }

                PlainText {
                  visible: instRow.isActive
                  text: strings.t("setup.activeBadge")
                  color: popup.okCol
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                  font.bold: true
                }

                Button {
                  visible: !instRow.isActive
                  text: strings.t("action.useInstance")
                  fontSize: Math.max(8, Style.font.caption - 2)
                  bordered: true
                  horizontalPadding: Style.space(7)
                  verticalPadding: Style.space(1)
                  foreground: popup.accent
                  accent: popup.accent
                  enabled: !popup.mutatingConfig
                  onClicked: popup.selectInstanceRequested(instRow.modelData.id)
                }

                Button {
                  iconText: "󰏫"
                  iconSize: Style.font.caption
                  tooltipText: Model.neutralizeMarkup(strings.t("action.editInstance"), 40)
                  horizontalPadding: Style.space(4)
                  verticalPadding: Style.space(1)
                  foreground: popup.editingInstanceId === instRow.modelData.id && !popup.addingInstance ? popup.accent : popup.muted
                  enabled: !popup.mutatingConfig
                  onClicked: popup._beginEditInstance(instRow.modelData, true)
                }

                Button {
                  text: instRow.remArmed ? strings.t("action.confirm") : ""
                  iconText: instRow.remArmed ? "" : "󰆴"
                  fontSize: Math.max(8, Style.font.caption - 2)
                  iconSize: Style.font.caption
                  tooltipText: Model.neutralizeMarkup(strings.t("action.removeInstance"), 40)
                  bordered: instRow.remArmed
                  horizontalPadding: Style.space(4)
                  verticalPadding: Style.space(1)
                  foreground: instRow.remArmed ? popup.critCol : popup.muted
                  accent: popup.critCol
                  enabled: !popup.mutatingConfig
                  onClicked: popup._armAction(instRow.remKey, function() {
                    popup.removeInstanceRequested(instRow.modelData.id)
                  })
                }
              }
            }
          }
        }

        // Collapsible 2-step HA token guide
        Rectangle {
          visible: popup.showGuide
          width: parent.width
          implicitHeight: visible ? guideCol.implicitHeight + Style.space(12) : 0
          radius: Style.space(4)
          color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.10)
          border.width: Style.spacing.hairline
          border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.35)
          Column {
            id: guideCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(6)
            spacing: Style.space(3)
            PlainText { width: parent.width; wrapMode: Text.WordWrap; text: strings.t("setup.guide1"); color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
            PlainText { width: parent.width; wrapMode: Text.WordWrap; text: strings.t("setup.guide2"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
          }
        }

        // Discovered HA chips
        Flow {
          visible: Model.toArray(popup.discoveredServers).length > 0
          width: parent.width
          spacing: Style.space(4)
          PlainText { text: strings.t("setup.discovered"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
          Repeater {
            model: Model.toArray(popup.discoveredServers)
            delegate: Rectangle {
              id: dsChip
              required property var modelData
              radius: Style.space(3)
              color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
              border.width: Style.spacing.hairline
              border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)
              implicitWidth: dsTxt.implicitWidth + Style.space(10)
              implicitHeight: Style.space(19)
              PlainText { id: dsTxt; anchors.centerIn: parent; text: dsChip.modelData.label + " (" + dsChip.modelData.url + ")"; color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                  if (!haNameInput.text.trim() && dsChip.modelData.label) haNameInput.text = dsChip.modelData.label
                  haUrlInput.text = dsChip.modelData.url
                  popup.prePinUrl = dsChip.modelData.url
                  popup.prePinHex = dsChip.modelData.fingerprintHex || ""
                }
              }
            }
          }
        }

        PlainText {
          visible: popup.scanDone && Model.toArray(popup.discoveredServers).length === 0
          width: parent.width
          text: strings.t("setup.noDiscovered")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
        }

        // Explicit form mode label so clicking Edit or + Add Instance gives immediate visual feedback
        PlainText {
          visible: Model.toArray(popup.instancesList).length > 0
          width: parent.width
          elide: Text.ElideRight
          text: (!popup.addingInstance && popup.editingInstanceId)
            ? strings.t("setup.editingBanner").arg(popup.editingInstanceName || popup.editingInstanceId)
            : strings.t("setup.addInstance")
          color: popup.accent
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
          font.bold: true
        }

        // Name + URL inputs
        RowLayout {
          width: parent.width
          spacing: Style.space(6)
          Rectangle {
            Layout.preferredWidth: Style.space(146)
            implicitHeight: Style.space(28)
            radius: Style.space(4)
            color: popup.inputBg
            border.width: Style.spacing.hairline
            border.color: haNameInput.activeFocus ? popup.accent : popup.cardBorder
            TextInput {
              id: haNameInput
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              verticalAlignment: TextInput.AlignVCenter
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              maximumLength: 28
              clip: true
              onAccepted: popup._submitConfigForm()
              PlainText { visible: haNameInput.text.length === 0; anchors.verticalCenter: parent.verticalCenter; text: strings.t("setup.namePlaceholder"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
            }
          }
          Rectangle {
            Layout.fillWidth: true
            implicitHeight: Style.space(28)
            radius: Style.space(4)
            color: popup.inputBg
            border.width: Style.spacing.hairline
            border.color: haUrlInput.activeFocus ? popup.accent : popup.cardBorder
            TextInput {
              id: haUrlInput
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              verticalAlignment: TextInput.AlignVCenter
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              maximumLength: 200
              clip: true
              onAccepted: popup._submitConfigForm()
              PlainText { visible: haUrlInput.text.length === 0; anchors.verticalCenter: parent.verticalCenter; text: strings.t("setup.urlPlaceholder"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
            }
          }
        }

        // Token input (bounded clipboard paste only) + Paste button
        RowLayout {
          width: parent.width
          spacing: Style.space(6)
          Rectangle {
            Layout.fillWidth: true
            implicitHeight: Style.space(28)
            radius: Style.space(4)
            color: popup.inputBg
            border.width: Style.spacing.hairline
            border.color: haTokenInput.activeFocus ? popup.accent : popup.cardBorder
            TextInput {
              id: haTokenInput
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              verticalAlignment: TextInput.AlignVCenter
              echoMode: TextInput.Password
              maximumLength: 1024
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              clip: true
              onAccepted: popup._submitConfigForm()
              Keys.onShortcutOverride: function(event) {
                if (event.matches(StandardKey.Paste)
                    || (event.key === Qt.Key_V && (event.modifiers & Qt.ControlModifier))
                    || (event.key === Qt.Key_Insert && (event.modifiers & Qt.ShiftModifier))) {
                  event.accepted = true
                }
              }
              Keys.onPressed: function(event) {
                if (event.matches(StandardKey.Paste)
                    || (event.key === Qt.Key_V && (event.modifiers & Qt.ControlModifier))
                    || (event.key === Qt.Key_Insert && (event.modifiers & Qt.ShiftModifier))) {
                  event.accepted = true
                  popup.pasteTokenRequested()
                }
              }
              MouseArea {
                anchors.fill: parent
                acceptedButtons: Qt.MiddleButton | Qt.RightButton
                onPressed: function(mouse) {
                  mouse.accepted = true
                  if (mouse.button === Qt.MiddleButton) popup.pasteTokenRequested()
                }
              }
              PlainText {
                visible: haTokenInput.text.length === 0
                anchors.verticalCenter: parent.verticalCenter
                text: (!popup.addingInstance && popup.editingInstanceId)
                  ? strings.t("setup.tokenKeepPlaceholder")
                  : strings.t("setup.tokenPlaceholder")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
              }
            }
          }
          Button {
            text: strings.t("action.paste")
            iconText: "󰅌"
            fontSize: Style.font.caption
            iconSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.fg
            accent: popup.accent
            onClicked: popup.pasteTokenRequested()
          }
        }

        // Self-signed TLS TOFU banner
        Rectangle {
          visible: popup.tlsUntrusted && popup.pendingFingerprint.length > 0
          width: parent.width
          implicitHeight: visible ? tlsCol.implicitHeight + Style.space(12) : 0
          radius: Style.space(4)
          color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.14)
          border.width: Style.spacing.hairline
          border.color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.55)
          Column {
            id: tlsCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(6)
            spacing: Style.space(4)
            PlainText { width: parent.width; wrapMode: Text.WordWrap; text: strings.t("setup.tlsWarning"); color: popup.warnCol; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: true }
            PlainText { width: parent.width; wrapMode: Text.WrapAnywhere; text: popup.pendingFingerprint; color: popup.fg; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
            Button {
              text: strings.t("action.trustPin")
              iconText: "󰌋"
              fontSize: Style.font.caption
              bordered: true
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(2)
              foreground: popup.warnCol
              accent: popup.warnCol
              enabled: !popup.mutatingConfig
              onClicked: popup.saveConfigRequested(
                popup.addingInstance ? "" : (popup.pendingInstanceId || popup.editingInstanceId),
                haNameInput.text.trim(),
                haUrlInput.text.trim() || popup.pendingUrl,
                haTokenInput.text.trim(),
                popup.pendingFingerprintHex,
                popup.addingInstance
              )
            }
          }
        }

        PlainText {
          visible: popup.lastError.length > 0 && !popup.tlsUntrusted
          width: parent.width
          wrapMode: Text.WordWrap
          text: popup.lastError
          color: popup.critCol
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
        }

        RowLayout {
          width: parent.width
          spacing: Style.space(6)
          Button {
            visible: popup.configured && Model.toArray(popup.instancesList).length <= 1
            text: popup.armedKey === "disconnect" ? strings.t("action.confirm") : strings.t("action.disconnect")
            fontSize: Style.font.caption
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.armedKey === "disconnect" ? popup.critCol : popup.muted
            enabled: !popup.mutatingConfig
            onClicked: popup._armAction("disconnect", function() { popup.clearConfigRequested() })
          }
          Item { Layout.fillWidth: true }
          Button {
            visible: popup.configured
            text: strings.t("action.cancel")
            fontSize: Style.font.caption
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.muted
            onClicked: { popup.showSetup = false; popup.addingInstance = false }
          }
          Button {
            text: popup.savingConfig
              ? strings.t("action.connecting")
              : ((!popup.addingInstance && popup.editingInstanceId) ? strings.t("action.saveChanges") : strings.t("action.connect"))
            fontSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(10)
            verticalPadding: Style.space(3)
            foreground: popup.fg
            accent: popup.accent
            enabled: !popup.mutatingConfig
            onClicked: popup._submitConfigForm()
          }
        }
      }
    }

    // ===================== TAB 1: FAVORITES =====================
    Column {
      visible: !popup.setupVisible && popup.activeTab === "favorites"
      width: parent.width
      spacing: Style.space(6)

      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(340), Math.max(Style.space(116), favCol.implicitHeight + Style.space(14)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: popup.favoriteItems.length === 0
          anchors.centerIn: parent
          width: parent.width - Style.space(36)
          horizontalAlignment: Text.AlignHCenter
          wrapMode: Text.WordWrap
          text: popup.configured ? strings.t("fav.empty") : strings.t("fav.setupEmpty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        Flickable {
          anchors.fill: parent
          anchors.margins: Style.space(6)
          contentWidth: width
          contentHeight: favCol.implicitHeight
          clip: true
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: favCol
            width: parent.width
            spacing: Style.space(4)

            Repeater {
              model: popup.favoriteItems
              delegate: Rectangle {
                id: fCard
                required property var modelData
                readonly property bool isScene: modelData.domain === "scene" || modelData.domain === "script"
                readonly property bool isSensor: modelData.domain === "sensor" || modelData.domain === "binary_sensor"
                readonly property bool isDev: !isScene && !isSensor
                readonly property bool isLight: modelData.domain === "light"
                readonly property bool isOn: Boolean(modelData.isOn)
                readonly property bool hasDim: isDev && Boolean(modelData.dimmable) && isOn
                readonly property bool hasExtras: isLight && Model.hasLightExtras(modelData, popup.scenesList)
                readonly property bool trayOpen: hasExtras && popup.expandedLightId === modelData.entityId
                readonly property color tintCol: isLight && isOn ? popup._lightTintColor(modelData) : popup.accent
                readonly property var guardedAct: Model.guardedActionForDevice(modelData, popup.activeInstanceId, popup.baseUrl)
                readonly property bool isArmed: Boolean(guardedAct && popup.armedKey === guardedAct.key)

                width: favCol.width
                implicitHeight: fCardCol.implicitHeight + Style.space(10)
                radius: Math.max(2, popup._cardRadius() - 2)
                color: isOn
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.13)
                  : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.025)
                border.width: Style.spacing.hairline
                border.color: trayOpen
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.60)
                  : (isOn ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.42) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08))

                ColumnLayout {
                  id: fCardCol
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.leftMargin: Style.space(9)
                  anchors.rightMargin: Style.space(7)
                  anchors.topMargin: Style.space(5)
                  spacing: Style.space(5)

                  RowLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(7)

                    PlainText {
                      text: Model.domainGlyph(fCard.modelData.domain, fCard.modelData.deviceClass || "")
                      color: fCard.isOn ? fCard.tintCol : popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Style.font.bodySmall
                    }

                    PlainText {
                      text: fCard.modelData.name
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.bodySmall
                      font.bold: fCard.isOn
                      elide: Text.ElideRight
                      Layout.fillWidth: true
                    }

                    Rectangle {
                      visible: Boolean(fCard.modelData.isGroup)
                      radius: Style.space(3)
                      color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
                      border.width: Style.spacing.hairline
                      border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.40)
                      implicitWidth: fGrpTxt.implicitWidth + Style.space(8)
                      implicitHeight: Style.space(15)
                      PlainText {
                        id: fGrpTxt
                        anchors.centerIn: parent
                        text: strings.t("devices.groupBadge") + (Number(fCard.modelData.memberCount) > 0 ? (" · " + fCard.modelData.memberCount) : "")
                        color: popup.accent
                        font.family: Style.font.family
                        font.pixelSize: Math.max(8, Style.font.caption - 2)
                        font.bold: true
                      }
                    }

                    // Sensor value
                    PlainText {
                      visible: fCard.isSensor
                      text: fCard.modelData.value + (fCard.modelData.unit ? (" " + fCard.modelData.unit) : "")
                      color: popup.accent
                      font.family: Style.font.family
                      font.pixelSize: Style.font.caption
                      font.bold: true
                    }

                    // Light color / scene tray toggle button
                    Rectangle {
                      visible: fCard.hasExtras && !popup.readOnlyMode
                      radius: Style.space(4)
                      color: fCard.trayOpen
                        ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24)
                        : (fColHov.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05))
                      border.width: Style.spacing.hairline
                      border.color: fCard.trayOpen ? popup.accent : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.16)
                      implicitWidth: fColRow.implicitWidth + Style.space(8)
                      implicitHeight: Style.space(20)
                      HoverHandler { id: fColHov }
                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: popup._toggleLightTray(fCard.modelData.entityId)
                      }
                      Row {
                        id: fColRow
                        anchors.centerIn: parent
                        spacing: Style.space(4)
                        Rectangle {
                          visible: fCard.isOn && Model.lightDisplayColorHex(fCard.modelData).length > 0
                          width: Style.space(8)
                          height: Style.space(8)
                          radius: width / 2
                          color: fCard.tintCol
                          border.width: Style.spacing.hairline
                          border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.35)
                          anchors.verticalCenter: parent.verticalCenter
                        }
                        PlainText {
                          text: "󰏘"
                          color: fCard.trayOpen ? popup.accent : popup.muted
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                          anchors.verticalCenter: parent.verticalCenter
                        }
                      }
                    }

                    // Scene Run button
                    Button {
                      visible: fCard.isScene && !popup.readOnlyMode
                      text: strings.t("action.runScene")
                      iconText: "󰐊"
                      fontSize: Style.font.caption
                      iconSize: Style.font.caption
                      bordered: true
                      horizontalPadding: Style.space(8)
                      verticalPadding: Style.space(2)
                      foreground: popup.fg
                      accent: popup.accent
                      onClicked: popup._emitService(fCard.modelData.domain, "turn_on", fCard.modelData.entityId, fCard.modelData.name, null)
                    }

                    // Device Toggle button
                    Button {
                      visible: fCard.isDev && !popup.readOnlyMode
                      text: fCard.isArmed ? popup._confirmLabel(fCard.modelData) : popup._stateLabel(fCard.modelData)
                      fontSize: Style.font.caption
                      bordered: true
                      horizontalPadding: Style.space(8)
                      verticalPadding: Style.space(2)
                      foreground: fCard.isArmed ? popup.warnCol : (fCard.isOn ? popup.accent : popup.muted)
                      accent: fCard.isArmed ? popup.warnCol : popup.accent
                      onClicked: popup._toggleDevice(fCard.modelData)
                    }

                    // Unpin star
                    Button {
                      iconText: "󰓎"
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(strings.t("action.unpin"), 40)
                      horizontalPadding: Style.space(3)
                      verticalPadding: Style.space(2)
                      foreground: popup.warnCol
                      onClicked: popup.toggleFavoriteRequested(fCard.modelData.entityId)
                    }
                  }

                  // Inline clickable brightness bar for active dimmable lights
                  RowLayout {
                    visible: fCard.hasDim && !popup.readOnlyMode
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(18)
                    spacing: Style.space(6)

                    Rectangle {
                      id: favBrightTrack
                      Layout.fillWidth: true
                      implicitHeight: Style.space(6)
                      radius: Style.space(3)
                      color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.14)
                      Rectangle {
                        width: parent.width * Math.max(0.04, Math.min(1, (Number(fCard.modelData.brightnessPct) || 0) / 100.0))
                        height: parent.height
                        radius: parent.radius
                        color: fCard.tintCol
                      }
                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: function(mouse) {
                          var pct = Math.max(5, Math.min(100, Math.round((mouse.x / Math.max(1, parent.width)) * 100)))
                          popup._emitService("light", "turn_on", fCard.modelData.entityId, fCard.modelData.name, { brightnessPct: pct })
                        }
                      }
                    }

                    Row {
                      spacing: Style.space(3)
                      Repeater {
                        model: [25, 50, 75, 100]
                        delegate: Rectangle {
                          id: bStep
                          required property int modelData
                          radius: Style.space(3)
                          color: Math.abs((Number(fCard.modelData.brightnessPct) || 0) - modelData) <= 8
                            ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.28)
                            : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
                          implicitWidth: bTxt.implicitWidth + Style.space(6)
                          implicitHeight: Style.space(15)
                          PlainText { id: bTxt; anchors.centerIn: parent; text: bStep.modelData + "%"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
                          MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: popup._emitService("light", "turn_on", fCard.modelData.entityId, fCard.modelData.name, { brightnessPct: bStep.modelData })
                          }
                        }
                      }
                    }
                  }

                  // Expandable Color, White Temp, Effects & Matching Scenes tray
                  Loader {
                    readonly property var targetDev: fCard.modelData
                    active: fCard.trayOpen && !popup.readOnlyMode
                    visible: active
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(18)
                    sourceComponent: lightColorTrayComp
                  }
                }
              }
            }
          }
        }
      }
    }

    // ===================== TAB 2: DEVICES =====================
    Column {
      visible: !popup.setupVisible && popup.activeTab === "devices"
      width: parent.width
      spacing: Style.space(7)

      RowLayout {
        width: parent.width
        spacing: Style.space(6)

        Rectangle {
          Layout.fillWidth: true
          implicitHeight: Style.space(28)
          radius: popup._cardRadius()
          color: popup.inputBg
          border.width: Style.spacing.hairline
          border.color: searchInput.activeFocus ? popup.accent : popup.cardBorder

          RowLayout {
            anchors.fill: parent
            anchors.leftMargin: Style.space(8)
            anchors.rightMargin: Style.space(6)
            spacing: Style.space(6)
            PlainText { text: "󰍉"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption }
            TextInput {
              id: searchInput
              Layout.fillWidth: true
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.bodySmall
              clip: true
              onTextChanged: popup.searchQuery = text
              PlainText { visible: searchInput.text.length === 0; anchors.verticalCenter: parent.verticalCenter; text: strings.t("devices.search"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption }
            }
          }
        }

        Button {
          visible: !popup.readOnlyMode && (Number(popup.summaryInfo.lightsOn) || 0) > 0
          readonly property string allOffKey: Model.allLightsOffConfirmKey(popup.activeInstanceId, popup.baseUrl)
          readonly property bool allOffArmed: Boolean(allOffKey && popup.armedKey === allOffKey)
          text: allOffArmed ? strings.t("action.confirm") : strings.t("action.allLightsOff")
          iconText: "󰌶"
          fontSize: Math.max(9, Style.font.caption - 1)
          iconSize: Style.font.caption
          bordered: true
          horizontalPadding: Style.space(7)
          verticalPadding: Style.space(3)
          foreground: allOffArmed ? popup.warnCol : popup.fg
          accent: popup.warnCol
          onClicked: if (allOffKey) popup._armAction(allOffKey, function() {
            popup._emitService("light", "turn_off", "all", strings.t("action.allLightsOff"), null)
          })
        }
      }

      // Domain filter chips
      Row {
        spacing: Style.space(4)
        Repeater {
          model: [
            { id: "all",      label: strings.t("devices.filterAll") },
            { id: "on",       label: strings.t("devices.filterOn") },
            { id: "lights",   label: strings.t("devices.filterLights") },
            { id: "switches", label: strings.t("devices.filterSwitches") },
            { id: "other",    label: strings.t("devices.filterOther") }
          ]
          delegate: Rectangle {
            id: dfChip
            required property var modelData
            readonly property bool isSel: popup.domainFilter === modelData.id
            radius: Style.space(4)
            color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : popup.cardBg
            border.width: Style.spacing.hairline
            border.color: isSel ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.55) : popup.cardBorder
            implicitWidth: dfTxt.implicitWidth + Style.space(12)
            implicitHeight: Style.space(21)
            PlainText { id: dfTxt; anchors.centerIn: parent; text: dfChip.modelData.label; color: dfChip.isSel ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); font.bold: dfChip.isSel }
            MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: popup.domainFilter = dfChip.modelData.id }
          }
        }
      }

      // Master brightness & color bar for all currently-on dimmable / color lights
      Rectangle {
        visible: !popup.readOnlyMode && popup.activeDimmableIds.length > 0 && (popup.domainFilter === "all" || popup.domainFilter === "on" || popup.domainFilter === "lights")
        readonly property bool canMasterColor: popup.activeColorIds.length > 0 || popup.activeColorTempIds.length > 0
        width: parent.width
        implicitHeight: visible ? (masterLightsCol.implicitHeight + Style.space(12)) : 0
        radius: popup._cardRadius()
        color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.08)
        border.width: Style.spacing.hairline
        border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.32)

        Column {
          id: masterLightsCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.leftMargin: Style.space(9)
          anchors.rightMargin: Style.space(7)
          anchors.topMargin: Style.space(6)
          spacing: Style.space(6)

          RowLayout {
            width: parent.width
            spacing: Style.space(7)

            PlainText { text: "󰌵"; color: popup.accent; font.family: Style.font.family; font.pixelSize: Style.font.caption }
            PlainText {
              text: strings.t("devices.activeLights").arg(popup.activeDimmableIds.length)
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
              font.bold: true
            }

            Rectangle {
              id: masterBrightTrack
              Layout.fillWidth: true
              implicitHeight: Style.space(6)
              radius: Style.space(3)
              color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.14)
              Rectangle {
                width: parent.width * Math.max(0.04, Math.min(1, popup.avgActiveBrightness / 100.0))
                height: parent.height
                radius: parent.radius
                color: popup.accent
              }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: function(mouse) {
                  var ids = popup.activeDimmableIds
                  if (!ids || ids.length === 0) return
                  var pct = Math.max(5, Math.min(100, Math.round((mouse.x / Math.max(1, parent.width)) * 100)))
                  popup._emitService("light", "turn_on", ids[0], strings.t("devices.activeLights").arg(ids.length), { brightnessPct: pct, entityIds: ids })
                }
              }
            }

            PlainText {
              text: popup.avgActiveBrightness + "%"
              color: popup.accent
              font.family: Style.font.family
              font.pixelSize: Math.max(8, Style.font.caption - 2)
              font.bold: true
            }

            Row {
              spacing: Style.space(3)
              Repeater {
                model: [25, 50, 75, 100]
                delegate: Rectangle {
                  id: mbStep
                  required property int modelData
                  radius: Style.space(3)
                  color: Math.abs(popup.avgActiveBrightness - modelData) <= 8
                    ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.28)
                    : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
                  implicitWidth: mbTxt.implicitWidth + Style.space(6)
                  implicitHeight: Style.space(16)
                  PlainText { id: mbTxt; anchors.centerIn: parent; text: mbStep.modelData + "%"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: {
                      var ids = popup.activeDimmableIds
                      if (!ids || ids.length === 0) return
                      popup._emitService("light", "turn_on", ids[0], strings.t("devices.activeLights").arg(ids.length), { brightnessPct: mbStep.modelData, entityIds: ids })
                    }
                  }
                }
              }
            }

            Button {
              visible: popup.activeColorIds.length > 0 || popup.activeColorTempIds.length > 0
              iconText: "󰏘"
              iconSize: Style.font.caption
              tooltipText: Model.neutralizeMarkup(strings.t("action.lightColor"), 48)
              bordered: true
              horizontalPadding: Style.space(5)
              verticalPadding: Style.space(1)
              foreground: popup.masterColorOpen ? popup.accent : popup.muted
              accent: popup.accent
              onClicked: popup.masterColorOpen = !popup.masterColorOpen
            }
          }

          // Master Color & White Temp Tray for all active lights
          Column {
            visible: popup.masterColorOpen && (popup.activeColorIds.length > 0 || popup.activeColorTempIds.length > 0)
            width: parent.width
            spacing: Style.space(5)

            RowLayout {
              visible: popup.activeColorIds.length > 0
              width: parent.width
              spacing: Style.space(6)

              Row {
                spacing: Style.space(4)
                Repeater {
                  model: Model.COLOR_PRESETS
                  delegate: Rectangle {
                    id: mcDot
                    required property var modelData
                    width: Style.space(15)
                    height: Style.space(15)
                    radius: width / 2
                    color: modelData.hex
                    border.width: Style.spacing.hairline
                    border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.30)
                    MouseArea {
                      anchors.fill: parent
                      cursorShape: Qt.PointingHandCursor
                      onClicked: {
                        var ids = popup.activeColorIds
                        if (!ids || ids.length === 0) return
                        popup._emitService("light", "turn_on", ids[0], strings.t("devices.activeLights").arg(ids.length), { rgbColor: mcDot.modelData.rgb, entityIds: ids })
                      }
                    }
                  }
                }
              }

              Rectangle {
                Layout.fillWidth: true
                implicitHeight: Style.space(12)
                radius: height / 2
                border.width: Style.spacing.hairline
                border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.28)
                gradient: Gradient {
                  orientation: Gradient.Horizontal
                  GradientStop { position: 0.00; color: "#ff0000" }
                  GradientStop { position: 0.17; color: "#ffff00" }
                  GradientStop { position: 0.33; color: "#00ff00" }
                  GradientStop { position: 0.50; color: "#00ffff" }
                  GradientStop { position: 0.67; color: "#0000ff" }
                  GradientStop { position: 0.83; color: "#ff00ff" }
                  GradientStop { position: 1.00; color: "#ff0000" }
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: function(mouse) {
                    var ids = popup.activeColorIds
                    if (!ids || ids.length === 0) return
                    var frac = Math.max(0, Math.min(1, mouse.x / Math.max(1, parent.width)))
                    popup._emitService("light", "turn_on", ids[0], strings.t("devices.activeLights").arg(ids.length), { rgbColor: Model.hueFractionToRgb(frac), entityIds: ids })
                  }
                }
              }
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(5)
              PlainText {
                text: strings.t("lights.whiteTemp")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
              }
              Row {
                spacing: Style.space(4)
                Repeater {
                  model: Model.TEMP_PRESETS
                  delegate: Rectangle {
                    id: mtChip
                    required property var modelData
                    radius: Style.space(3)
                    color: mtHov.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.12) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05)
                    border.width: Style.spacing.hairline
                    border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.14)
                    implicitWidth: mtRow.implicitWidth + Style.space(10)
                    implicitHeight: Style.space(18)
                    HoverHandler { id: mtHov }
                    MouseArea {
                      anchors.fill: parent
                      cursorShape: Qt.PointingHandCursor
                      onClicked: popup._applyMasterTemp(mtChip.modelData)
                    }
                    Row {
                      id: mtRow
                      anchors.centerIn: parent
                      spacing: Style.space(4)
                      Rectangle { width: Style.space(7); height: Style.space(7); radius: width / 2; color: mtChip.modelData.hex; anchors.verticalCenter: parent.verticalCenter }
                      PlainText { text: strings.t(mtChip.modelData.labelKey); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); anchors.verticalCenter: parent.verticalCenter }
                    }
                  }
                }
              }
            }

            RowLayout {
              width: parent.width
              spacing: Style.space(5)
              PlainText {
                text: strings.t("lights.moods")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
              }
              Flow {
                Layout.fillWidth: true
                spacing: Style.space(4)
                Repeater {
                  model: Model.MOOD_PRESETS
                  delegate: Rectangle {
                    id: mmChip
                    required property var modelData
                    radius: Style.space(3)
                    color: mmHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.20) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05)
                    border.width: Style.spacing.hairline
                    border.color: mmHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.50) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.14)
                    implicitWidth: mmRow.implicitWidth + Style.space(10)
                    implicitHeight: Style.space(18)
                    HoverHandler { id: mmHov }
                    MouseArea {
                      anchors.fill: parent
                      cursorShape: Qt.PointingHandCursor
                      onClicked: popup._applyMasterMood(mmChip.modelData)
                    }
                    Row {
                      id: mmRow
                      anchors.centerIn: parent
                      spacing: Style.space(4)
                      Rectangle { width: Style.space(7); height: Style.space(7); radius: width / 2; color: mmChip.modelData.hex; anchors.verticalCenter: parent.verticalCenter }
                      PlainText { text: strings.t(mmChip.modelData.labelKey); color: mmHov.hovered ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); anchors.verticalCenter: parent.verticalCenter }
                    }
                  }
                }
              }
            }
          }
        }
      }

      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(296), Math.max(Style.space(110), devCol.implicitHeight + Style.space(14)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: popup.filteredDevices.length === 0
          anchors.centerIn: parent
          text: strings.t("devices.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        Flickable {
          anchors.fill: parent
          anchors.margins: Style.space(6)
          contentWidth: width
          contentHeight: devCol.implicitHeight
          clip: true
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds

          Column {
            id: devCol
            width: parent.width
            spacing: Style.space(4)

            Repeater {
              model: popup.filteredDevices.slice(0, 60)
              delegate: Rectangle {
                id: dRow
                required property var modelData
                readonly property bool isFav: Model.isFavorite(popup.favoritesCsv, modelData.entityId)
                readonly property bool isLight: modelData.domain === "light"
                readonly property bool hasDim: isLight && Boolean(modelData.dimmable) && Boolean(modelData.isOn)
                readonly property bool hasExtras: isLight && Model.hasLightExtras(modelData, popup.scenesList)
                readonly property bool trayOpen: hasExtras && popup.expandedLightId === modelData.entityId
                readonly property color tintCol: isLight && modelData.isOn ? popup._lightTintColor(modelData) : popup.accent
                readonly property var guardedAct: Model.guardedActionForDevice(modelData, popup.activeInstanceId, popup.baseUrl)
                readonly property bool isArmed: Boolean(guardedAct && popup.armedKey === guardedAct.key)

                width: devCol.width
                implicitHeight: dRowCol.implicitHeight + Style.space(10)
                radius: Math.max(2, popup._cardRadius() - 2)
                color: modelData.isOn
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.11)
                  : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.025)
                border.width: Style.spacing.hairline
                border.color: trayOpen
                  ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.60)
                  : (modelData.isOn ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.35) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.07))

                ColumnLayout {
                  id: dRowCol
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.leftMargin: Style.space(9)
                  anchors.rightMargin: Style.space(7)
                  anchors.topMargin: Style.space(5)
                  spacing: Style.space(5)

                  RowLayout {
                    Layout.fillWidth: true
                    spacing: Style.space(7)

                    PlainText {
                      text: Model.domainGlyph(dRow.modelData.domain, "")
                      color: dRow.modelData.isOn ? dRow.tintCol : popup.muted
                      font.family: Style.font.family
                      font.pixelSize: Style.font.bodySmall
                    }

                    PlainText {
                      text: dRow.modelData.name
                      color: popup.fg
                      font.family: Style.font.family
                      font.pixelSize: Style.font.bodySmall
                      font.bold: dRow.modelData.isOn
                      elide: Text.ElideRight
                      Layout.fillWidth: true
                    }

                    Rectangle {
                      visible: Boolean(dRow.modelData.isGroup)
                      radius: Style.space(3)
                      color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
                      border.width: Style.spacing.hairline
                      border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.40)
                      implicitWidth: dGrpTxt.implicitWidth + Style.space(8)
                      implicitHeight: Style.space(15)
                      PlainText {
                        id: dGrpTxt
                        anchors.centerIn: parent
                        text: strings.t("devices.groupBadge") + (Number(dRow.modelData.memberCount) > 0 ? (" · " + dRow.modelData.memberCount) : "")
                        color: popup.accent
                        font.family: Style.font.family
                        font.pixelSize: Math.max(8, Style.font.caption - 2)
                        font.bold: true
                      }
                    }

                    // Light color / scene tray toggle button
                    Rectangle {
                      visible: dRow.hasExtras && !popup.readOnlyMode
                      radius: Style.space(4)
                      color: dRow.trayOpen
                        ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.24)
                        : (dColHov.hovered ? Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.05))
                      border.width: Style.spacing.hairline
                      border.color: dRow.trayOpen ? popup.accent : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.16)
                      implicitWidth: dColRow.implicitWidth + Style.space(8)
                      implicitHeight: Style.space(20)
                      HoverHandler { id: dColHov }
                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: popup._toggleLightTray(dRow.modelData.entityId)
                      }
                      Row {
                        id: dColRow
                        anchors.centerIn: parent
                        spacing: Style.space(4)
                        Rectangle {
                          visible: dRow.modelData.isOn && Model.lightDisplayColorHex(dRow.modelData).length > 0
                          width: Style.space(8)
                          height: Style.space(8)
                          radius: width / 2
                          color: dRow.tintCol
                          border.width: Style.spacing.hairline
                          border.color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.35)
                          anchors.verticalCenter: parent.verticalCenter
                        }
                        PlainText {
                          text: "󰏘"
                          color: dRow.trayOpen ? popup.accent : popup.muted
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                          anchors.verticalCenter: parent.verticalCenter
                        }
                      }
                    }

                    Button {
                      iconText: dRow.isFav ? "󰓎" : "󰓒"
                      iconSize: Style.font.caption
                      tooltipText: Model.neutralizeMarkup(dRow.isFav ? strings.t("action.unpin") : strings.t("action.pin"), 40)
                      horizontalPadding: Style.space(3)
                      verticalPadding: Style.space(2)
                      foreground: dRow.isFav ? popup.warnCol : popup.muted
                      onClicked: popup.toggleFavoriteRequested(dRow.modelData.entityId)
                    }

                    Button {
                      visible: !popup.readOnlyMode
                      text: dRow.isArmed ? popup._confirmLabel(dRow.modelData) : popup._stateLabel(dRow.modelData)
                      fontSize: Style.font.caption
                      bordered: true
                      horizontalPadding: Style.space(8)
                      verticalPadding: Style.space(2)
                      foreground: dRow.isArmed ? popup.warnCol : (dRow.modelData.isOn ? popup.accent : popup.muted)
                      accent: dRow.isArmed ? popup.warnCol : popup.accent
                      onClicked: popup._toggleDevice(dRow.modelData)
                    }
                  }

                  // Inline clickable brightness bar + presets for active dimmable lights & light groups
                  RowLayout {
                    visible: dRow.hasDim && !popup.readOnlyMode
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(18)
                    spacing: Style.space(6)

                    Rectangle {
                      Layout.fillWidth: true
                      implicitHeight: Style.space(6)
                      radius: Style.space(3)
                      color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.14)
                      Rectangle {
                        width: parent.width * Math.max(0.04, Math.min(1, (Number(dRow.modelData.brightnessPct) || 0) / 100.0))
                        height: parent.height
                        radius: parent.radius
                        color: dRow.tintCol
                      }
                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: function(mouse) {
                          var pct = Math.max(5, Math.min(100, Math.round((mouse.x / Math.max(1, parent.width)) * 100)))
                          popup._emitService("light", "turn_on", dRow.modelData.entityId, dRow.modelData.name, { brightnessPct: pct })
                        }
                      }
                    }

                    Row {
                      spacing: Style.space(3)
                      Repeater {
                        model: [25, 50, 75, 100]
                        delegate: Rectangle {
                          id: dbStep
                          required property int modelData
                          radius: Style.space(3)
                          color: Math.abs((Number(dRow.modelData.brightnessPct) || 0) - modelData) <= 8
                            ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.28)
                            : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.06)
                          implicitWidth: dbTxt.implicitWidth + Style.space(6)
                          implicitHeight: Style.space(15)
                          PlainText { id: dbTxt; anchors.centerIn: parent; text: dbStep.modelData + "%"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
                          MouseArea {
                            anchors.fill: parent
                            cursorShape: Qt.PointingHandCursor
                            onClicked: popup._emitService("light", "turn_on", dRow.modelData.entityId, dRow.modelData.name, { brightnessPct: dbStep.modelData })
                          }
                        }
                      }
                    }
                  }

                  // Expandable Color, White Temp, Effects & Matching Scenes tray
                  Loader {
                    readonly property var targetDev: dRow.modelData
                    active: dRow.trayOpen && !popup.readOnlyMode
                    visible: active
                    Layout.fillWidth: true
                    Layout.leftMargin: Style.space(18)
                    sourceComponent: lightColorTrayComp
                  }
                }
              }
            }
          }
        }
      }
    }

    // ===================== TAB 3: CLIMATE & SENSORS =====================
    Column {
      visible: !popup.setupVisible && popup.activeTab === "climate"
      width: parent.width
      spacing: Style.space(7)

      // Thermostats
      Column {
        visible: Model.toArray(popup.thermostatsList).length > 0
        width: parent.width
        spacing: Style.space(5)

        Repeater {
          model: Model.toArray(popup.thermostatsList).slice(0, 4)
          delegate: Rectangle {
            id: thCard
            required property var modelData
            width: parent.width
            height: Style.space(48)
            radius: popup._cardRadius()
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(10)
              anchors.rightMargin: Style.space(8)
              spacing: Style.space(8)

              PlainText { text: "󰔏"; color: popup.accent; font.family: Style.font.family; font.pixelSize: Style.font.subtitle }

              Column {
                Layout.fillWidth: true
                spacing: 1
                PlainText { text: thCard.modelData.name; color: popup.fg; font.family: Style.font.family; font.pixelSize: Style.font.bodySmall; font.bold: true }
                PlainText {
                  text: (thCard.modelData.currentTemp !== null ? (thCard.modelData.currentTemp.toFixed(1) + thCard.modelData.unit + " · ") : "") + thCard.modelData.hvacMode
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                }
              }

              Button {
                visible: !popup.readOnlyMode && thCard.modelData.targetTemp !== null
                text: "−"
                fontSize: Style.font.bodySmall
                bordered: true
                horizontalPadding: Style.space(7)
                verticalPadding: Style.space(2)
                foreground: popup.fg
                accent: popup.accent
                onClicked: popup._emitService("climate", "set_temperature", thCard.modelData.entityId, thCard.modelData.name, { temperature: thCard.modelData.targetTemp - 0.5 })
              }

              PlainText {
                visible: thCard.modelData.targetTemp !== null
                text: thCard.modelData.targetTemp !== null ? (thCard.modelData.targetTemp.toFixed(1) + thCard.modelData.unit) : ""
                color: popup.accent
                font.family: Style.font.family
                font.pixelSize: Style.font.bodySmall
                font.bold: true
              }

              Button {
                visible: !popup.readOnlyMode && thCard.modelData.targetTemp !== null
                text: "+"
                fontSize: Style.font.bodySmall
                bordered: true
                horizontalPadding: Style.space(7)
                verticalPadding: Style.space(2)
                foreground: popup.fg
                accent: popup.accent
                onClicked: popup._emitService("climate", "set_temperature", thCard.modelData.entityId, thCard.modelData.name, { temperature: thCard.modelData.targetTemp + 0.5 })
              }
            }
          }
        }
      }

      // 2-column Live Sensor Grid
      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(240), Math.max(Style.space(96), sensGrid.implicitHeight + Style.space(16)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: Model.toArray(popup.sensorsList).length === 0 && Model.toArray(popup.thermostatsList).length === 0
          anchors.centerIn: parent
          text: strings.t("climate.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        GridLayout {
          id: sensGrid
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(8)
          columns: 2
          columnSpacing: Style.space(6)
          rowSpacing: Style.space(6)

          Repeater {
            model: Model.toArray(popup.sensorsList).slice(0, 10)
            delegate: Rectangle {
              id: sTile
              required property var modelData
              Layout.fillWidth: true
              Layout.preferredWidth: 1
              implicitHeight: Style.space(36)
              radius: Math.max(2, popup._cardRadius() - 2)
              color: sTile.modelData.active ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.14) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.025)
              border.width: Style.spacing.hairline
              border.color: sTile.modelData.active ? Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.45) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08)

              RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(8)
                spacing: Style.space(6)
                PlainText { text: Model.domainGlyph(sTile.modelData.domain, sTile.modelData.deviceClass); color: sTile.modelData.active ? popup.warnCol : popup.accent; font.family: Style.font.family; font.pixelSize: Style.font.caption }
                PlainText { text: sTile.modelData.name; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1); elide: Text.ElideRight; Layout.fillWidth: true }
                PlainText { text: sTile.modelData.value + (sTile.modelData.unit ? (" " + sTile.modelData.unit) : ""); color: popup.fg; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: true }
              }
            }
          }
        }
      }
    }

    // ===================== TAB 4: SCENES & SCRIPTS =====================
    Column {
      visible: !popup.setupVisible && popup.activeTab === "scenes"
      width: parent.width
      spacing: Style.space(6)

      Rectangle {
        visible: Model.toArray(popup.scenesList).length > 0
        width: parent.width
        implicitHeight: Style.space(28)
        radius: popup._cardRadius()
        color: popup.inputBg
        border.width: Style.spacing.hairline
        border.color: sceneSearchInput.activeFocus ? popup.accent : popup.cardBorder

        RowLayout {
          anchors.fill: parent
          anchors.leftMargin: Style.space(8)
          anchors.rightMargin: Style.space(6)
          spacing: Style.space(6)
          PlainText { text: "󰍉"; color: popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption }
          TextInput {
            id: sceneSearchInput
            Layout.fillWidth: true
            color: popup.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.bodySmall
            clip: true
            onTextChanged: popup.sceneSearchQuery = text
            PlainText { visible: sceneSearchInput.text.length === 0; anchors.verticalCenter: parent.verticalCenter; text: strings.t("scenes.search"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption }
          }
        }
      }

      Rectangle {
        width: parent.width
        implicitHeight: Math.min(Style.space(310), Math.max(Style.space(100), scGrid.implicitHeight + Style.space(16)))
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        clip: true

        PlainText {
          visible: popup.filteredScenes.length === 0
          anchors.centerIn: parent
          text: strings.t("scenes.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.bodySmall
        }

        Flickable {
          anchors.fill: parent
          anchors.margins: Style.space(8)
          contentWidth: width
          contentHeight: scGrid.implicitHeight
          clip: true
          interactive: contentHeight > height
          boundsBehavior: Flickable.StopAtBounds

          GridLayout {
            id: scGrid
            width: parent.width
            columns: 2
            columnSpacing: Style.space(6)
            rowSpacing: Style.space(6)

            Repeater {
              model: popup.filteredScenes.slice(0, 60)
              delegate: Rectangle {
                id: scTile
                required property var modelData
                readonly property bool isFav: Model.isFavorite(popup.favoritesCsv, modelData.entityId)
                Layout.fillWidth: true
                Layout.preferredWidth: 1
                implicitHeight: Boolean(modelData.groupName) ? Style.space(42) : Style.space(38)
                radius: Math.max(2, popup._cardRadius() - 2)
                color: scHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.03)
                border.width: Style.spacing.hairline
                border.color: scHov.hovered ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.48) : Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.08)

                HoverHandler { id: scHov }

                RowLayout {
                  anchors.fill: parent
                  anchors.leftMargin: Style.space(8)
                  anchors.rightMargin: Style.space(6)
                  spacing: Style.space(6)

                  PlainText { text: Model.domainGlyph(scTile.modelData.domain, ""); color: popup.accent; font.family: Style.font.family; font.pixelSize: Style.font.caption }
                  Column {
                    Layout.fillWidth: true
                    spacing: 0
                    PlainText { width: parent.width; text: scTile.modelData.name; color: popup.fg; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: true; elide: Text.ElideRight }
                    PlainText { visible: Boolean(scTile.modelData.groupName); width: parent.width; text: scTile.modelData.groupName || ""; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); elide: Text.ElideRight }
                  }

                  Button {
                    iconText: scTile.isFav ? "󰓎" : "󰓒"
                    iconSize: Style.font.caption
                    tooltipText: Model.neutralizeMarkup(scTile.isFav ? strings.t("action.unpin") : strings.t("action.pin"), 40)
                    horizontalPadding: Style.space(3)
                    verticalPadding: Style.space(2)
                    foreground: scTile.isFav ? popup.warnCol : popup.muted
                    onClicked: popup.toggleFavoriteRequested(scTile.modelData.entityId)
                  }

                  Button {
                    visible: !popup.readOnlyMode
                    text: strings.t("action.runScene")
                    fontSize: Math.max(9, Style.font.caption - 1)
                    bordered: true
                    horizontalPadding: Style.space(7)
                    verticalPadding: Style.space(2)
                    foreground: popup.fg
                    accent: popup.accent
                    onClicked: popup._emitService(scTile.modelData.domain, "turn_on", scTile.modelData.entityId, scTile.modelData.name, null)
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
