import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Services.SystemTray
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "Model.js" as Model

Panel {
  id: root
  moduleName: "hex"
  ipcTarget: "hex"
  manageIpc: false

  // "" is the main page; a setting id drills the panel into its choice list.
  property string page: ""
  property int rowIndex: 0
  property bool cursorActive: false
  property double nowSec: Date.now() / 1000

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family
  readonly property real iconSize: Math.max(10, Math.min(24, Number(setting("iconSize", 18))))
  readonly property real barGlyphSize: Style.bar.iconSize > 0
    ? Math.round(Style.bar.iconSize * iconSize / 18)
    : Style.space(iconSize)

  // Observe Hex's StatusNotifierItem so we detect service starts/stops promptly
  // without heavy polling when the panel is closed.
  readonly property var trayItem: {
    var values = SystemTray.items.values
    for (var i = 0; i < values.length; i++) {
      if (String(values[i].id || "").toLowerCase() === "hex") return values[i]
    }
    return null
  }

  readonly property bool serviceOn: hex.powerBusy ? hex.powerOn : (hex.running || trayItem !== null)
  readonly property color barIconColor: serviceOn ? barForeground : Qt.darker(barForeground, 1.55)
  readonly property string powerHint: hex.powerOn ? strings.t("power.turnOff") : strings.t("power.turnOn")
  readonly property string liveState: {
    var p = String(hex.phase || "").toLowerCase()
    if (p === "recording" || p === "listening") return strings.t("status.recording")
    if (p === "transcribing" || p === "processing" || p === "pasting") return strings.t("status.processing")
    return ""
  }

  readonly property var settingRows: {
    var list = [
      { id: "model", label: strings.t("row.model") },
      { id: "language", label: strings.t("row.language") }
    ]
    if (hex.styleEnabled) list.push({ id: "style", label: strings.t("row.style") })
    list.push({ id: "microphone", label: strings.t("row.microphone") })
    list.push({ id: "audio", label: strings.t("row.audio") })
    return list
  }

  readonly property var rows: ["power"].concat(hex.running
    ? settingRows.map(function(r) { return r.id })
        .concat(["dictate"])
        .concat(hex.last ? ["last", "history", "modes", "settings"] : ["history", "modes", "settings"])
    : ["settings"])

  readonly property var pageOptions: optionsFor(page)
  readonly property bool pageHasFooterAction: page === "model"
  readonly property string currentRow: cursorActive && page === "" ? rows[Math.min(rowIndex, rows.length - 1)] : ""

  function optionsFor(id) {
    if (id === "model") return hex.models
    if (id === "language") return hex.languages
    if (id === "style") return hex.styleEnabled ? hex.styles : []
    if (id === "microphone") return hex.microphones
    if (id === "audio") return hex.audioBehaviorOptions
    return []
  }

  function valueOf(id) {
    if (id === "model") return hex.model
    if (id === "language") return hex.language
    if (id === "style") return hex.style
    if (id === "microphone") return hex.microphone
    if (id === "audio") return hex.audioBehavior
    return ""
  }

  function titleOf(id) {
    for (var i = 0; i < settingRows.length; i++) if (settingRows[i].id === id) return settingRows[i].label
    return ""
  }

  function labelOf(id) {
    var options = optionsFor(id)
    var index = Model.optionIndex(options, valueOf(id))
    if (index >= 0) return String(options[index].label)
    if (id === "model") return hex.modelName || hex.model
    if (id === "language") return hex.languageLabel || hex.language
    return ""
  }

  function openPage(id, byPointer) {
    page = id
    rowIndex = Math.max(0, Model.optionIndex(optionsFor(id), valueOf(id)))
    if (byPointer) cursorActive = false
    Qt.callLater(scrollCursorIntoView)
  }

  function leavePage(byPointer) {
    var from = page
    page = ""
    panelFlick.contentY = 0
    rowIndex = Math.max(0, rows.indexOf(from))
    if (byPointer) cursorActive = false
  }

  function choose(value, byPointer) {
    if (page === "model") hex.setModel(value)
    else if (page === "language") hex.setLanguage(value)
    else if (page === "style") hex.setStyle(value)
    else if (page === "microphone") hex.setMicrophone(value)
    else if (page === "audio") hex.setAudioBehavior(value)
    leavePage(byPointer)
  }

  function moveCursor(dx, dy) {
    cursorActive = true
    if (page !== "") {
      if (dx < 0) { leavePage(); return }
      if (dy === 0) return
      var maxIdx = pageOptions.length - 1 + (pageHasFooterAction ? 1 : 0)
      rowIndex = Math.max(-1, Math.min(maxIdx, rowIndex + dy))
      scrollCursorIntoView()
      return
    }
    if (dx > 0 && optionsFor(currentRow).length > 0) { openPage(currentRow); return }
    if (dy === 0) return
    rowIndex = Math.max(0, Math.min(rows.length - 1, rowIndex + dy))
  }

  function setRowCursor(id) {
    cursorActive = true
    rowIndex = Math.max(0, rows.indexOf(id))
  }

  function activateCursor() {
    if (page !== "") {
      if (rowIndex < 0) leavePage()
      else if (rowIndex < pageOptions.length) choose(String(pageOptions[rowIndex].value))
      else if (pageHasFooterAction && rowIndex === pageOptions.length) {
        hex.openWindow("models")
        root.close()
      }
      return
    }
    activate(currentRow)
  }

  function activate(id) {
    if (optionsFor(id).length > 0) openPage(id)
    else if (id === "dictate") { hex.toggleDictation(); root.close() }
    else if (id === "last") hex.copyLast()
    else if (id === "history") { hex.openWindow("history"); root.close() }
    else if (id === "modes") { hex.openWindow("modes"); root.close() }
    else if (id === "settings") { hex.openWindow("settings"); root.close() }
    else if (id === "power") hex.togglePower()
  }

  function scrollCursorIntoView() {
    if (page === "" || rowIndex < 0 || rowIndex >= optionColumn.children.length) return
    var item = optionColumn.children[rowIndex]
    Qt.callLater(function() {
      if (!item) return
      var margin = Style.space(6)
      var top = item.mapToItem(panelFlick.contentItem, 0, 0).y
      var bottom = top + item.height
      var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
      if (top < panelFlick.contentY + margin) panelFlick.contentY = Math.max(0, top - margin)
      else if (bottom > panelFlick.contentY + panelFlick.height - margin) panelFlick.contentY = Math.min(maxY, bottom + margin - panelFlick.height)
    })
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  property bool centredOnBar: false

  function inMiddleOfBar() {
    var window = root.QsWindow.window
    if (!window) return false
    var vertical = root.bar && root.bar.vertical
    var at = root.mapToItem(null, root.width / 2, root.height / 2)
    var span = vertical ? window.height : window.width
    var middle = vertical ? at.y : at.x
    return span > 0 && middle > span / 3 && middle < span * 2 / 3
  }

  function openPanel() {
    root.centredOnBar = root.inMiddleOfBar()
    root.open()
    if (root.centredOnBar) Qt.callLater(function() {
      if (root.opened && root.bar) root.bar.setCenterHoverRevealSuppressed(true)
    })
  }

  function togglePanel() {
    if (root.opened) root.close()
    else root.openPanel()
  }

  onOpenedChanged: if (!opened && centredOnBar && bar) {
    bar.setCenterHoverRevealSuppressed(false)
  } else if (opened) {
    page = ""
    cursorActive = false
    rowIndex = 0
    nowSec = Date.now() / 1000
    panelFlick.contentY = 0
    hex.refresh()
    Qt.callLater(function() { keyCatcher.forceActiveFocus() })
  }

  onTrayItemChanged: hex.refresh()

  Service {
    id: hex
  }
  // Exposed for the offscreen QML test harness.
  property alias service: hex

  // omarchy-shell hex toggle | page model | dictate | refresh
  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.openPanel() }
    function close(): void { root.close() }
    function show(): void { root.openPanel() }
    function hide(): void { root.close() }
    function toggle(): void { root.togglePanel() }
    function refresh(): string { hex.refresh(); return "ok" }
    function dictate(): string { hex.toggleDictation(); return "ok" }
    function pasteLast(): string { hex.pasteLast(strings.t("flash.pasted")); return "ok" }
    function page(name: string): string {
      if (root.optionsFor(name).length === 0) return "unknown page: " + name
      root.openPanel()
      Qt.callLater(function() { root.openPage(name) })
      return "ok"
    }
  }

  Component.onCompleted: hex.refresh()

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    iconComponent: Component { Item {} }

    HexGlyph {
      x: (button.width - width) / 2
      y: (button.height - height) / 2
      size: root.barGlyphSize
      color: root.barIconColor
      phase: hex.phase
      active: root.serviceOn
      showMarker: true
    }

    onPressed: function(buttonCode) {
      if (buttonCode === Qt.RightButton) hex.openWindow("settings")
      else if (buttonCode === Qt.MiddleButton) hex.toggleDictation()
      else root.togglePanel()
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    centerOnBar: root.centredOnBar
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(360))
    contentHeight: panel.fittedContentHeight(column.implicitHeight, Style.space(560))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; return }
        root.moveCursor(dx, dy)
      }
      onActivateRequested: if (root.cursorActive) root.activateCursor()
      onCloseRequested: {
        if (root.page !== "") root.leavePage()
        else root.close()
      }
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        var key = t.toLowerCase()
        if (key === "c") hex.copyLast()
        else if (key === "p") { hex.pasteLast(strings.t("flash.pasted")); root.close() }
        else if (key === "d") { hex.toggleDictation(); root.close() }
        else if (key === "r") hex.refresh()
      }

      Flickable {
        id: panelFlick
        anchors.fill: parent
        contentWidth: width
        contentHeight: column.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick
        interactive: contentHeight > height
        ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

        Column {
          id: column
          x: Style.space(2)
          width: panelFlick.width - Style.space(4)
          spacing: Style.space(12)

          Hero { width: parent.width }

          PanelSeparator { foreground: root.foreground }

          // ---- Main page ----------------------------------------------------

          Column {
            visible: root.page === "" && hex.running
            width: parent.width
            spacing: Style.space(6)

            Repeater {
              model: root.settingRows
              SettingRow {
                required property var modelData
                rowId: modelData.id
                label: modelData.label
                value: root.labelOf(modelData.id)
              }
            }
          }

          PanelSeparator {
            visible: root.page === "" && hex.running
            foreground: root.foreground
          }

          Column {
            visible: root.page === "" && hex.running
            width: parent.width
            spacing: Style.space(6)

            ActionRow {
              rowId: "dictate"
              glyph: hex.phase === "recording" ? "󰓛" : "󰍬"
              label: hex.phase === "recording"
                ? strings.t("action.stopDictation")
                : strings.t("action.startDictation")
              hint: "Alt+Space"
              accentGlyph: hex.phase === "recording"
            }

            LastDictation {
              visible: hex.last !== null
              width: parent.width
            }

            ActionRow {
              rowId: "history"
              glyph: "󰋚"
              label: strings.t("action.viewHistory")
              chevron: true
            }
          }

          PanelSeparator {
            visible: root.page === "" && hex.running
            foreground: root.foreground
          }

          Column {
            visible: root.page === ""
            width: parent.width
            spacing: Style.space(6)

            ActionRow {
              visible: hex.running
              rowId: "modes"
              glyph: "󰘳"
              label: strings.t("action.modes")
              chevron: true
            }

            ActionRow {
              rowId: "settings"
              glyph: "󰒓"
              label: strings.t("action.settings")
            }
          }

          // ---- Choice page --------------------------------------------------

          Column {
            visible: root.page !== ""
            width: parent.width
            spacing: Style.space(6)

            BackRow { width: parent.width }

            Column {
              id: optionColumn
              width: parent.width
              spacing: Style.space(2)

              Repeater {
                model: root.pageOptions
                OptionRow {
                  required property var modelData
                  required property int index
                  width: optionColumn.width
                  option: modelData
                  optionIndex: index
                }
              }

              FooterOptionRow {
                visible: root.pageHasFooterAction
                width: optionColumn.width
                optionIndex: root.pageOptions.length
                glyph: "󰇚"
                label: strings.t("action.manageModels")
                onTriggered: {
                  hex.openWindow("models")
                  root.close()
                }
              }
            }
          }
        }
      }
    }
  }

  // Keeps relative timestamps ("2m ago") accurate while the panel stays open.
  Timer {
    interval: 30000
    repeat: true
    running: root.opened
    onTriggered: root.nowSec = Date.now() / 1000
  }

  // Full refresh every 3s while the popup is open.
  Timer {
    interval: 3000
    repeat: true
    running: root.opened && !hex.powerBusy
    onTriggered: hex.refresh()
  }

  // Lightweight live-status check every 2.5s while closed and running so the
  // bar icon catches recordings started outside Omarchy bindings too.
  Timer {
    interval: 2500
    repeat: true
    running: !root.opened && root.serviceOn && !hex.powerBusy && !hex.busyPhase && !hex.warming
    onTriggered: hex.refreshFast()
  }

  // ---- Components -----------------------------------------------------------

  component Hero: Item {
    id: heroRoot
    readonly property color heroDim: Qt.darker(root.foreground, 1.4)
    implicitHeight: Math.max(heroIcon.implicitHeight, heroLabels.implicitHeight, powerSwitch.implicitHeight)

    HexGlyph {
      id: heroIcon
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      size: Style.font.display
      color: root.foreground
      phase: hex.phase
      active: hex.running
      showMarker: false
      opacity: hex.running ? 1.0 : 0.5
    }

    ToggleSwitch {
      id: powerSwitch
      objectName: "powerSwitch"
      checked: hex.powerOn
      busy: hex.powerBusy
      hasCursor: root.currentRow === "power"
      foreground: root.foreground
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      onHovered: function(on) { if (on) root.setRowCursor("power") }
      onToggled: hex.togglePower()

      PanelToolTip {
        visible: powerSwitch.containsMouse
        text: Model.plainText(root.powerHint)
        fontFamily: root.fontFamily
      }
    }

    Column {
      id: heroLabels
      anchors.left: heroIcon.right
      anchors.leftMargin: Style.space(14)
      anchors.right: parent.right
      anchors.rightMargin: powerSwitch.width + Style.space(12)
      anchors.verticalCenter: parent.verticalCenter
      spacing: Style.space(2)

      Text {
        id: heroTitle
        textFormat: Text.PlainText
        text: "Hex"
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.subtitle
        font.bold: true
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        readonly property string message: hex.actionIsError ? "" : hex.actionStatus
        readonly property string subtitleText: {
          if (message !== "") return message
          if ((hex.powerBusy && hex.powerOn) || hex.warming) return strings.t("status.startingUp")
          if (!hex.powerOn || !hex.running) return strings.t("status.off")
          return Model.heroSubtitle(hex.running, hex.powerOn, hex.powerBusy, hex.phase, hex.modelName, hex.backendKind)
        }
        text: subtitleText.toUpperCase()
        color: heroRoot.heroDim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1.2
        elide: Text.ElideRight
      }
    }

    BorderSurface {
      visible: root.liveState !== ""
      anchors.right: powerSwitch.left
      anchors.rightMargin: Style.space(8)
      anchors.verticalCenter: heroLabels.verticalCenter
      implicitWidth: statePill.implicitWidth + Style.space(10)
      implicitHeight: statePill.implicitHeight + Style.space(4)
      color: "transparent"
      borderSpec: Border.controlSpec("normal", root.foreground, Commons.Color.accent)
      radius: Style.cornerRadius

      Text {
        id: statePill
        textFormat: Text.PlainText
        anchors.centerIn: parent
        text: root.liveState
        color: hex.phase === "recording" ? root.urgent : heroRoot.heroDim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
      }
    }
  }

  component SettingRow: CursorSurface {
    id: settingRow
    property string rowId: ""
    property string label: ""
    property string value: ""

    width: parent ? parent.width : implicitWidth
    hasCursor: root.currentRow === rowId
    foreground: root.foreground
    implicitHeight: settingContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setRowCursor(settingRow.rowId)
      onClicked: root.openPage(settingRow.rowId, true)
    }

    RowLayout {
      id: settingContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        text: settingRow.label
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        horizontalAlignment: Text.AlignRight
        text: settingRow.value
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        text: "\u203a"
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }
    }
  }

  component BackRow: CursorSurface {
    id: backRow
    hasCursor: root.cursorActive && root.page !== "" && root.rowIndex < 0
    foreground: root.foreground
    implicitHeight: backContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: { root.cursorActive = true; root.rowIndex = -1 }
      onClicked: root.leavePage(true)
    }

    RowLayout {
      id: backContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        text: "\u2039"
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: root.titleOf(root.page)
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        font.bold: true
        elide: Text.ElideRight
      }
    }
  }

  component OptionRow: CursorSurface {
    id: optionRow
    property var option: null
    property int optionIndex: 0
    readonly property string optionValue: option ? String(option.value) : ""
    readonly property bool selected: optionValue === root.valueOf(root.page)

    hasCursor: root.cursorActive && root.page !== "" && root.rowIndex === optionIndex
    foreground: root.foreground
    implicitHeight: optionContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: { root.cursorActive = true; root.rowIndex = optionRow.optionIndex }
      onClicked: root.choose(optionRow.optionValue, true)
    }

    RowLayout {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        Layout.preferredWidth: Style.space(14)
        text: optionRow.selected ? "" : ""
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        id: optionContent
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: optionRow.option ? String(optionRow.option.label) : ""
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          font.bold: optionRow.selected
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          visible: text !== ""
          text: optionRow.option && optionRow.option.caption ? String(optionRow.option.caption) : ""
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }
    }
  }

  component FooterOptionRow: CursorSurface {
    id: footerRow
    property int optionIndex: 0
    property string glyph: ""
    property string label: ""
    signal triggered()

    hasCursor: root.cursorActive && root.page !== "" && root.rowIndex === optionIndex
    foreground: root.foreground
    implicitHeight: footerContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: { root.cursorActive = true; root.rowIndex = footerRow.optionIndex }
      onClicked: footerRow.triggered()
    }

    RowLayout {
      id: footerContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        Layout.preferredWidth: Style.space(14)
        text: footerRow.glyph
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.bodySmall
        Layout.alignment: Qt.AlignVCenter
      }

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: footerRow.label
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        elide: Text.ElideRight
      }

      Text {
        textFormat: Text.PlainText
        text: "\u203a"
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
      }
    }
  }

  component LastDictation: CursorSurface {
    id: lastRow
    hasCursor: root.currentRow === "last"
    foreground: root.foreground
    implicitHeight: lastContent.implicitHeight + Style.spacing.rowPaddingX * 2

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setRowCursor("last")
      onClicked: hex.copyLast()
    }

    ColumnLayout {
      id: lastContent
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(4)

      Text {
        textFormat: Text.PlainText
        Layout.fillWidth: true
        text: hex.last ? String(hex.last.text || "") : ""
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        wrapMode: Text.WordWrap
        maximumLineCount: 3
        elide: Text.ElideRight
      }

      RowLayout {
        Layout.fillWidth: true
        spacing: Style.space(8)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: [Model.statsLine(hex.last), hex.last ? Model.ago(hex.last.createdAt, root.nowSec) : ""]
                  .filter(function(part) { return part !== "" }).join(" · ")
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          text: hex.copied ? strings.t("last.copied") : strings.t("last.copyHint")
          opacity: lastRow.hasCursor || hex.copied ? 1 : 0
          color: hex.copied ? root.foreground : root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
        }
      }
    }
  }

  component ActionRow: CursorSurface {
    id: actionRow
    property string rowId: ""
    property string glyph: ""
    property string label: ""
    property string caption: ""
    property string hint: ""
    property bool chevron: false
    property bool accentGlyph: false

    width: parent ? parent.width : implicitWidth
    hasCursor: root.currentRow === rowId
    foreground: root.foreground
    implicitHeight: actionContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: root.setRowCursor(actionRow.rowId)
      onClicked: root.activate(actionRow.rowId)
    }

    RowLayout {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Style.space(10)
      anchors.rightMargin: Style.space(10)
      spacing: Style.space(8)

      Text {
        textFormat: Text.PlainText
        text: actionRow.glyph
        color: actionRow.accentGlyph ? root.urgent : root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        id: actionContent
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: actionRow.label
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideRight
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          visible: actionRow.caption !== ""
          text: actionRow.caption
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      Text {
        textFormat: Text.PlainText
        visible: actionRow.hint !== ""
        text: actionRow.hint
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        Layout.alignment: Qt.AlignVCenter
      }

      Text {
        textFormat: Text.PlainText
        visible: actionRow.chevron
        text: "\u203a"
        color: root.foreground
        font.family: root.fontFamily
        font.pixelSize: Style.font.body
        Layout.alignment: Qt.AlignVCenter
      }
    }
  }
}
