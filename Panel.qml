import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Bar widget for a local llama.cpp router (local-llm.service + the bundled bin/lllm CLI).
// Click: panel. Right-click: unload the model in VRAM. Middle-click: web UI.
Panel {
  id: root
  moduleName: "io.github.0w3n-n.local-llm"
  ipcTarget: "io.github.0w3n-n.local-llm"
  manageIpc: false

  readonly property Item panelFlick: panel.loadedContent ? panel.loadedContent.panelFlick : null
  readonly property Item modelColumn: panel.loadedContent ? panel.loadedContent.modelColumn : null

  property string focusSection: "header"   // header | models | actions
  property int modelIndex: 0
  property int actionIndex: 0
  property bool cursorActive: false

  // What the icon's lower (attention) triangle shows (see LlmIcon.qml).
  readonly property string iconMode: {
    // An engine model can be loading or serving while the router is off.
    if (llm.anyLoading) return "loading"
    if (!llm.serverOn && !llm.loadedModel) return "stopped"
    if (!llm.loadedModel) return "idle"
    if (llm.thinking) return "thinking"
    if (llm.loadedAsleep) return "asleep"
    return "ready"
  }
  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property color urgent: bar ? bar.urgent : Commons.Color.urgent
  readonly property color accent: Commons.Color.accent
  readonly property color dim: Qt.darker(foreground, 1.55)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  // The icon's upper half (VRAM gauge) takes cool colours from the theme, so
  // it sits apart from the bar colour the attention half (the model at work)
  // is drawn in: "ch3" -> blue -> "ch2" from the theme's scope.json when it
  // ships one, otherwise the theme's blue -> cyan. Re-read whenever the theme changes.
  readonly property string themeDir: (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state") + "/omarchy/current"
  property var themeScope: ({})
  property var themeColors: ({})
  function hexOr(value, fallback) {
    var v = String(value || "")
    return /^#[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$/.test(v) ? v : fallback
  }
  // Gradient low -> mid -> high (violet -> periwinkle -> cyan on most themes).
  // "Card nearly full" lifts the cool end to its brightest (bright cyan, else a
  // lightened high colour), so the gauge stays in one cool family beside the
  // bar colour instead of switching to a warm hue.
  readonly property color gaugeColor: hexOr(themeScope.ch3, hexOr(themeColors.blue, Commons.Color.accent))
  readonly property color gaugeMid: hexOr(themeColors.blue, hexOr(themeColors.bright_blue, gaugeColor))
  readonly property color gaugeHigh: hexOr(themeScope.ch2, hexOr(themeColors.cyan, gaugeMid))
  readonly property color warnColor: hexOr(themeColors.bright_cyan, Qt.lighter(gaugeHigh, 1.35))
  // The gauge colour for a share of VRAM (what the icon's tip shows).
  function vramColor(frac) {
    var f = Math.max(0, Math.min(1, frac))
    var a = f < 0.5 ? gaugeColor : gaugeMid, b = f < 0.5 ? gaugeMid : gaugeHigh, t = f < 0.5 ? f * 2 : (f - 0.5) * 2
    return Qt.rgba(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, 1)
  }

  function parseScope(text) {
    try {
      var parsed = JSON.parse(String(text || "{}"))
      var out = {}
      for (var k in parsed) if (/^[a-z0-9_]{1,24}$/.test(k)) out[k] = hexOr(parsed[k], undefined)
      return out
    } catch (e) { return ({}) }
  }

  function parseColorsToml(text) {
    var out = {}
    var lines = String(text || "").split("\n")
    for (var i = 0; i < lines.length && i < 400; i++) {
      var m = lines[i].match(/^\s*([a-z_]{1,32})\s*=\s*"(#[0-9a-fA-F]{6}(?:[0-9a-fA-F]{2})?)"/)
      if (m) out[m[1]] = m[2]
    }
    return out
  }

  function plain(text) {
    return String(text || "").replace(/[<>&]/g, "")
  }

  function barTooltip() {
    if (!llm.polled) return ""
    if (!llm.online && !llm.loadedModel) return llm.installed ? strings.t("tip.stopped") : strings.t("tip.notSetUp")
    if (!llm.loadedModel) return strings.t("tip.idle")
    var state = llm.thinking ? strings.t("tip.generating")
      : llm.loadedAsleep ? strings.t("tip.asleep") : strings.t("tip.ready")
    var line = strings.t("tip.model").arg(plain(root.modelLabel(llm.loadedModel))).arg(state)
    if (llm.vramMiB >= 0 && llm.gpuTotalMiB > 0)
      line += "\n" + strings.t("tip.vram").arg(gib(llm.vramMiB)).arg(gib(llm.gpuTotalMiB))
    if (llm.gpuNearlyFull) line += "\n" + strings.t("tip.full")
    return line
  }

  // [glyph, i18n key, handler]
  readonly property var actions: [
    { glyph: "󰇚", key: "action.pull", run: function() { llm.runCli("pull"); root.close() } },
    { glyph: "󰍛", key: "action.llmfit", run: function() { llm.runCli("fit"); root.close() } },
    { glyph: "󰖟", key: "action.webui", run: function() { llm.openWebUi(); root.close() } },
    { glyph: "󰏫", key: "action.presets", run: function() { llm.openPresets(); root.close() } },
    { glyph: "󰦪", key: "action.logs", run: function() { llm.runCli("logs"); root.close() } },
    { glyph: "󰆍", key: "action.sandbox", run: function() { llm.runCli("sandbox shell"); root.close() } }
  ]

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  function gib(mib) {
    return Commons.I18n.formatNumber(mib / 1024, 1)
  }

  function heroMeta() {
    if (!llm.polled) return strings.t("hero.checking")
    if (llm.desiredServer === 1) return strings.t("hero.starting")
    if (llm.desiredServer === 0) return strings.t("hero.stopping")
    if (!llm.online) {
      if (llm.unitState === "failed") return strings.t("hero.failed")
      if (llm.unitState === "activating") return strings.t("hero.starting")
      if (!llm.installed) return strings.t("hero.notSetUp")
      return strings.t("hero.stopped")
    }
    for (var i = 0; i < llm.models.length; i++)
      if (llm.statusOf(llm.models[i]) === "loading") return strings.t("hero.loading").arg(modelLabel(llm.models[i]))
    if (llm.loadedModel && llm.thinking) return strings.t("hero.thinking").arg(modelLabel(llm.loadedModel))
    if (llm.loadedModel) return llm.loadedAsleep
      ? strings.t("hero.asleep").arg(modelLabel(llm.loadedModel))
      : strings.t("hero.serving").arg(modelLabel(llm.loadedModel))
    return strings.tn("hero.idle", llm.models.length).arg(Commons.I18n.formatNumber(llm.models.length))
  }

  function modelLabel(m) {
    return m ? (m.engine ? m.name : m.id) : ""
  }

  // 262144 -> "256K", 1048576 -> "1M"
  function ctxLabel(n) {
    if (!(n > 0)) return ""
    if (n >= 1048576 && n % 1048576 === 0) return Commons.I18n.formatNumber(n / 1048576, 0) + "M"
    return Commons.I18n.formatNumber(Math.round(n / 1024), 0) + "K"
  }

  // Context the model runs with and the speed measured at that size (n/a until it has run at it).
  function ctxSpeedText(id, ctx) {
    if (!(ctx > 0)) return ""
    var tps = llm.speedAt(id, ctx)
    return strings.t("model.ctx").arg(ctxLabel(ctx)) + " · "
      + (tps >= 0 ? strings.t("model.tps").arg(Commons.I18n.formatNumber(tps, tps < 10 ? 1 : 0)) : strings.t("model.tpsNone"))
  }

  function statusText(m) {
    var st = llm.statusOf(m)
    var parts = [strings.t("status." + st)]
    if (st === "loaded" && llm.vramMiB >= 0)
      parts[0] = strings.t("status.loadedVram").arg(gib(llm.vramMiB))
    var cs = ctxSpeedText(m.id, m.ctx)
    if (cs !== "") parts.push(cs)
    if (m.engine) parts.push(strings.t("model.engine"))
    // score and size first, so they survive when a narrow panel cuts the line short
    var r = llm.rankOf(m)
    if (r) parts.push(r.failed ? strings.t("rank.failed")
      : r.measured ? strings.t("rank.score").arg(r.score) : strings.t("rank.estimated").arg(r.score))
    if (r && r.sizeGb >= 0) parts.push(strings.t("rank.size").arg(Commons.I18n.formatNumber(r.sizeGb, 1)))
    if (r && r.measured && !r.failed && r.tps >= 0) parts.push(strings.t("rank.measured").arg(r.tps).arg(r.quiz))
    if (m.vision) parts.push(strings.t("model.vision"))
    if (m.aliases.length > 0) parts.push(strings.t("model.alias").arg(m.aliases.join(", ")))
    return parts.join(" · ")
  }

  function ensureCursor() {
    if (focusSection === "models" && llm.models.length === 0) focusSection = "actions"
    modelIndex = Math.max(0, Math.min(modelIndex, llm.models.length - 1))
    actionIndex = Math.max(0, Math.min(actionIndex, actions.length - 1))
  }

  function moveCursor(dx, dy) {
    cursorActive = true
    ensureCursor()
    if (focusSection === "actions" && dx !== 0) {
      actionIndex = Math.max(0, Math.min(actions.length - 1, actionIndex + dx))
      return
    }
    if (dy === 0) return
    if (focusSection === "header") {
      if (dy > 0) {
        if (llm.models.length > 0) { focusSection = "models"; modelIndex = 0 }
        else focusSection = "actions"
      }
    } else if (focusSection === "models") {
      if (dy < 0 && modelIndex === 0) focusSection = "header"
      else if (dy > 0 && modelIndex === llm.models.length - 1) focusSection = "actions"
      else modelIndex = Math.max(0, Math.min(llm.models.length - 1, modelIndex + dy))
    } else if (focusSection === "actions" && dy < 0) {
      if (llm.models.length > 0) { focusSection = "models"; modelIndex = llm.models.length - 1 }
      else focusSection = "header"
    }
    scrollCursorIntoView()
  }

  function activateCursor() {
    ensureCursor()
    if (focusSection === "header") { llm.toggleServer(); if (!llm.installed) root.close() }
    else if (focusSection === "models") llm.toggleModel(llm.models[modelIndex])
    else if (focusSection === "actions") actions[actionIndex].run()
  }

  function scrollCursorIntoView() {
    if (!panelFlick) return
    if (focusSection === "header") { panelFlick.contentY = 0; return }
    if (focusSection === "actions") { panelFlick.contentY = Math.max(0, panelFlick.contentHeight - panelFlick.height); return }
    if (!modelColumn || modelIndex >= modelColumn.children.length) return
    var item = modelColumn.children[modelIndex]
    Qt.callLater(function() {
      if (!item || !panelFlick) return
      var margin = Style.space(6)
      var top = item.mapToItem(panelFlick.contentItem, 0, 0).y
      var bottom = top + item.height
      var maxY = Math.max(0, panelFlick.contentHeight - panelFlick.height)
      if (top < panelFlick.contentY + margin) panelFlick.contentY = Math.max(0, top - margin)
      else if (bottom > panelFlick.contentY + panelFlick.height - margin)
        panelFlick.contentY = Math.min(maxY, bottom + margin - panelFlick.height)
    })
  }

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  onOpenedChanged: if (opened) {
    cursorActive = false
    focusSection = "header"
    if (panelFlick) panelFlick.contentY = 0
    Qt.callLater(function() { if (panel.loadedContent) panel.loadedContent.forceActiveFocus() })
  }

  FileView {
    path: root.themeDir + "/theme.name"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: { scopeView.reload(); colorsView.reload() }
    onLoadFailed: { scopeView.reload(); colorsView.reload() }
  }
  FileView {
    id: scopeView
    path: root.themeDir + "/theme/scope.json"
    printErrors: false
    onLoaded: root.themeScope = root.parseScope(text())
    onLoadFailed: root.themeScope = ({})
  }
  FileView {
    id: colorsView
    path: root.themeDir + "/theme/colors.toml"
    printErrors: false
    onLoaded: root.themeColors = root.parseColorsToml(text())
    onLoadFailed: root.themeColors = ({})
  }

  Service {
    id: llm
    settings: root.settings
    watching: root.opened
  }

  ShellIpc {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): string { llm.refresh(true); return "ok" }
    function unload(): string { llm.unloadAll(); return "ok" }
    function status(): string {
      // English on purpose: scripts read this.
      if (!llm.online) return "offline"
      return "mode=" + root.iconMode + (llm.loadedModel ? " model=" + llm.loadedModel.id : "")
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    tooltipText: root.barTooltip()
    // The bar scales a custom icon to fit its icon size by the bounds of what
    // it draws, which for the diamond would shrink it and vary with its state.
    // The button gets a steady, invisible icon-sized box instead, and the
    // diamond is drawn over it below at its own size, unscaled.
    iconComponent: Component {
      Item {
        width: Style.bar.iconSize
        height: Style.bar.iconSize
        Rectangle { anchors.fill: parent; color: "transparent" }
      }
    }
    onPressed: function(b) {
      if (b === Qt.RightButton) llm.unloadAll()
      else if (b === Qt.MiddleButton) llm.openWebUi()
      else root.toggle()
    }
  }

  // The bar icon itself, over the button's placeholder: a little larger than
  // a glyph (its corners are empty), centred on whole pixels, and following the
  // button's press feedback and dimming.
  LlmIcon {
    id: barIcon
    x: Math.round((button.width - width) / 2 * dpr) / dpr
    y: Math.round((button.height - height) / 2 * dpr) / dpr
    // Cells sit on whole screen pixels, so only a few sizes exist: pick the
    // grid (4 or 5) and step whose diamond comes closest to 1.15x the bar's
    // icon size, which matches a square glyph's weight (the tips are thin).
    readonly property var fit: {
      var target = Style.bar.iconSize * 1.15 * dpr
      var best = null
      for (var g = 4; g <= 5; g++) {
        var span = (g - 1) * 2 + 2 / (1 + gapRatio)
        for (var h = 2; h <= 12; h++) {
          var extent = 2 * (g - 1) * h + Math.max(2, Math.round(2 * h / (1 + gapRatio)))
          var off = Math.abs(extent - target)
          if (!best || off < best.off - 0.01) best = { grid: g, diamond: (h + 0.3) * span / dpr, off: off }
        }
      }
      return best
    }
    grid: fit.grid
    diamond: fit.diamond
    scale: button.pressScale
    opacity: button.opacity
    color: root.barForeground
    gaugeLow: root.gaugeColor
    gaugeMid: root.gaugeMid
    gaugeHigh: root.gaugeHigh
    gaugeWarn: root.warnColor
    gauge: llm.vramFraction
    warn: llm.gpuNearlyFull
    mode: root.iconMode
  }


  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight, Style.space(560))

    content: PanelKeyCatcher {
      id: keyCatcher
      property alias panelFlick: panelFlick
      property alias modelColumn: modelColumn
      implicitHeight: column.implicitHeight
      anchors.fill: parent
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; return }
        root.moveCursor(dx, dy)
      }
      onActivateRequested: if (root.cursorActive) root.activateCursor()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onTextKey: function(t) {
        var k = String(t).toLowerCase()
        if (k === "r") llm.refresh(true)
        else if (k === "s") llm.toggleServer()
        else if (k === "u") llm.unloadAll()
        else if (k === "p") root.actions[0].run()
        else if (k === "f") root.actions[1].run()
        else if (k === "w") root.actions[2].run()
        else if (k === "e") root.actions[3].run()
        else if (k === "l") root.actions[4].run()
        else if (k === "b") root.actions[5].run()
        else if (k === "t" && root.focusSection === "models" && llm.models.length > 0) {
          root.ensureCursor()
          llm.openTune(llm.models[root.modelIndex])
        }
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
          width: panelFlick.width
          spacing: Style.space(12)

          Item {
            id: header
            width: parent.width
            implicitHeight: hero.implicitHeight
            readonly property bool ringVisible: root.cursorActive && root.focusSection === "header"
            function focusHero() { root.cursorActive = true; root.focusSection = "header" }

            PanelHero {
              id: hero
              width: parent.width
              title: strings.t("title")
              meta: root.heroMeta()
              foreground: root.foreground
              fontFamily: root.fontFamily
              iconComponent: Component {
                LlmIcon {
                  iconSize: Style.font.display
                  diamond: Style.font.display * 1.4
                  grid: 5
                  color: root.foreground
                  gaugeLow: root.gaugeColor
                  gaugeMid: root.gaugeMid
                  gaugeHigh: root.gaugeHigh
                  gaugeWarn: root.warnColor
                  gauge: llm.vramFraction
                  warn: llm.gpuNearlyFull
                  mode: root.iconMode
                }
              }
              trailingControl: Component {
                ToggleSwitch {
                  id: powerSwitch
                  checked: llm.serverOn
                  busy: llm.busy || llm.desiredServer !== -1
                  hasCursor: header.ringVisible
                  foreground: hero.foreground
                  onHovered: function(on) { if (on) header.focusHero() }
                  onToggled: { llm.toggleServer(); if (!llm.installed) root.close() }

                  PanelToolTip {
                    visible: powerSwitch.containsMouse
                    text: !llm.installed ? strings.t("server.setup")
                      : llm.serverOn ? strings.t("server.stop") : strings.t("server.start")
                    fontFamily: hero.fontFamily
                  }
                }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: llm.lastError !== ""
            width: parent.width
            text: llm.lastError
            color: root.urgent
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          Column {
            visible: llm.online
            width: parent.width
            spacing: Style.spacing.labelGap
            InfoPair {
              label: strings.t("info.api")
              value: llm.baseUrl + "/v1"
            }
            InfoPair {
              visible: llm.vramMiB >= 0 && llm.gpuTotalMiB > 0
              label: strings.t("info.vram")
              value: strings.t("info.vramValue").arg(root.gib(llm.vramMiB)).arg(root.gib(llm.gpuTotalMiB))
              valueColor: llm.gpuNearlyFull ? root.warnColor : root.vramColor(llm.vramFraction)
            }

            // Legend for the icon's two halves, drawn with the same triangles.
            Row {
              width: parent.width
              spacing: Style.space(14)
              topPadding: Style.space(4)

              Row {
                spacing: Style.space(5)
                Text { textFormat: Text.PlainText; text: "▼"; color: root.foreground; font.family: root.fontFamily; font.pixelSize: Style.font.bodySmall }
                Text { textFormat: Text.PlainText; text: strings.t("legend.attention"); color: root.dim; font.family: root.fontFamily; font.pixelSize: Style.font.caption; anchors.verticalCenter: parent.verticalCenter }
              }
              Row {
                spacing: Style.space(5)
                Text { textFormat: Text.PlainText; text: "▲"; color: llm.gpuNearlyFull ? root.warnColor : root.vramColor(llm.vramFraction); font.family: root.fontFamily; font.pixelSize: Style.font.bodySmall }
                Text { textFormat: Text.PlainText; text: strings.t("legend.vram"); color: root.dim; font.family: root.fontFamily; font.pixelSize: Style.font.caption; anchors.verticalCenter: parent.verticalCenter }
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            visible: llm.polled && !llm.online && llm.desiredServer === -1
            width: parent.width
            text: !llm.installed ? strings.t("offline.setupHelp")
              : llm.unitState === "failed" ? strings.t("offline.failedHelp") : strings.t("offline.help")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
            wrapMode: Text.WordWrap
          }

          PanelSeparator {
            visible: llm.online || llm.engineModels.length > 0
            foreground: root.foreground
          }

          Column {
            visible: llm.online || llm.engineModels.length > 0
            width: parent.width
            spacing: Style.space(10)

            PanelSectionHeader {
              text: strings.t("models.header")
              foreground: root.foreground
              fontFamily: root.fontFamily
            }

            Text {
              visible: llm.models.length === 0
              width: parent.width
              text: strings.t("models.empty")
              textFormat: Text.PlainText
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.WordWrap
            }

            Column {
              id: modelColumn
              visible: llm.models.length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: llm.models
                Column {
                  id: rowBlock
                  required property var modelData
                  required property int index
                  width: modelColumn.width
                  spacing: Style.space(4)
                  ModelRow {
                    width: parent.width
                    entry: rowBlock.modelData
                    rowIndex: rowBlock.index
                  }
                  TuneEditor {
                    width: parent.width
                    visible: llm.tuneId !== "" && llm.tuneId === rowBlock.modelData.id
                    entry: rowBlock.modelData
                  }
                }
              }
            }
          }

          PanelSeparator { foreground: root.foreground }

          Row {
            id: actionRow
            spacing: Style.space(6)
            anchors.horizontalCenter: parent.horizontalCenter

            Repeater {
              model: root.actions
              PanelActionButton {
                required property var modelData
                required property int index
                iconText: modelData.glyph
                tooltipText: strings.t(modelData.key)
                foreground: root.foreground
                fontFamily: root.fontFamily
                bordered: true
                hasCursor: root.cursorActive && root.focusSection === "actions" && root.actionIndex === index
                enabled: modelData.key !== "action.webui" || llm.online
                onHovered: function(on) {
                  if (!on) return
                  root.cursorActive = true
                  root.focusSection = "actions"
                  root.actionIndex = index
                }
                onClicked: modelData.run()
              }
            }
          }

          Text {
            textFormat: Text.PlainText
            width: parent.width
            text: strings.t("keys.hint")
            color: root.dim
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.WordWrap
          }
        }
      }
    }
  }

  component ModelRow: CursorSurface {
    id: row
    property var entry: null
    property int rowIndex: 0
    readonly property string st: llm.statusOf(entry)
    readonly property bool isOn: st === "loaded" || st === "sleeping" || st === "loading"

    hasCursor: root.cursorActive && root.focusSection === "models" && root.modelIndex === rowIndex
    foreground: root.foreground
    implicitHeight: rowContent.implicitHeight + Style.spacing.rowPaddingX

    MouseArea {
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onEntered: {
        root.cursorActive = true
        root.focusSection = "models"
        root.modelIndex = row.rowIndex
      }
      onClicked: llm.toggleModel(row.entry)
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
        text: row.st === "loaded" || row.st === "sleeping" ? "󰄯" : (row.st === "failed" ? "󰅙" : (row.isOn || row.st === "unloading" ? "󰪞" : "󰄰"))
        color: row.st === "loaded" ? root.accent : row.st === "sleeping" ? root.dim : (row.st === "failed" ? root.urgent : root.dim)
        font.family: root.fontFamily
        font.pixelSize: Style.font.icon
        Layout.alignment: Qt.AlignVCenter
      }

      ColumnLayout {
        id: rowContent
        Layout.fillWidth: true
        spacing: Style.space(1)

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: root.modelLabel(row.entry)
          color: root.foreground
          font.family: root.fontFamily
          font.pixelSize: Style.font.body
          elide: Text.ElideMiddle
        }

        Text {
          textFormat: Text.PlainText
          Layout.fillWidth: true
          text: row.entry ? root.statusText(row.entry) : ""
          color: root.dim
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }
      }

      PanelActionButton {
        iconText: "󰒓"
        tooltipText: strings.t("tune.open")
        foreground: llm.tuneId === (row.entry ? row.entry.id : "") ? root.accent : root.foreground
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: llm.openTune(row.entry)
      }

      PanelActionButton {
        iconText: row.isOn ? "󰓛" : "󰐊"
        tooltipText: row.isOn ? strings.t("model.unload") : strings.t("model.load")
        foreground: root.foreground
        fontFamily: root.fontFamily
        Layout.alignment: Qt.AlignVCenter
        onClicked: llm.toggleModel(row.entry)
      }
    }
  }

  // A model's settings: each one steps through the choices `lllm tune` offers;
  // Apply writes the changed ones (presets.ini for the router's models, the
  // personal recipe for the engine's) and reloads the model if it runs.
  component TuneEditor: Column {
    id: editor
    property var entry: null
    readonly property var info: llm.tuneInfo
    readonly property var picks: llm.tunePicks
    spacing: Style.space(6)
    leftPadding: Style.space(10)
    rightPadding: Style.space(10)
    bottomPadding: Style.space(4)

    function pick(param) {
      var i = picks[param.key]
      return param.choices[i === undefined ? param.start : i]
    }
    function step(param, d) {
      var p = Object.assign({}, picks)
      var i = (p[param.key] === undefined ? param.start : p[param.key]) + d
      p[param.key] = Math.max(0, Math.min(param.choices.length - 1, i))
      llm.tunePicks = p
    }
    function changed() {
      var out = ({})
      if (!info) return out
      for (var i = 0; i < info.params.length; i++) {
        var param = info.params[i]
        var v = pick(param)
        if (v !== param.choices[param.start]) out[param.key] = v
      }
      return out
    }
    function valueText(key, v) {
      if (v === null || v === undefined) return strings.t("tune.default")
      if (key === "ctx") return root.ctxLabel(v)
      if (key === "moe") return v === 0 ? strings.t("tune.off") : strings.t("tune.mib").arg(Commons.I18n.formatNumber(v, 0))
      if (key === "kv") return String(v)
      if (key === "top_k") return v === 0 ? strings.t("tune.off") : Commons.I18n.formatNumber(v, 0)
      return Commons.I18n.formatNumber(v, key === "top_p" ? 2 : 1)
    }
    readonly property var ctxParam: {
      if (!info) return null
      for (var i = 0; i < info.params.length; i++) if (info.params[i].key === "ctx") return info.params[i]
      return null
    }
    readonly property int chosenCtx: ctxParam ? Number(pick(ctxParam)) || 0 : 0
    readonly property bool dirty: Object.keys(changed()).length > 0

    Text {
      textFormat: Text.PlainText
      width: parent.width - editor.leftPadding - editor.rightPadding
      visible: text !== ""
      text: llm.tuneApplying ? (editor.entry && editor.entry.engine ? strings.t("tune.applyingEngine") : strings.t("tune.applying"))
        : llm.tuneLoading && !editor.info ? strings.t("tune.reading") : ""
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
    }

    Repeater {
      model: editor.info ? editor.info.params : []
      Item {
        id: paramRow
        required property var modelData
        width: editor.width - editor.leftPadding - editor.rightPadding
        implicitHeight: Math.max(paramLabel.implicitHeight, stepper.implicitHeight)
        readonly property int at: editor.picks[modelData.key] === undefined ? modelData.start : editor.picks[modelData.key]
        // A packaged recipe can't be edited, but its shipped context sizes can be picked.
        readonly property bool stepable: !!editor.info && (editor.info.editable || modelData.key === "ctx")

        Text {
          id: paramLabel
          textFormat: Text.PlainText
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          text: strings.t("tune." + paramRow.modelData.key)
          color: root.foreground
          opacity: 0.7
          font.family: root.fontFamily
          font.pixelSize: Style.font.bodySmall
        }

        Row {
          id: stepper
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.space(2)
          PanelActionButton {
            iconText: "󰅁"
            tooltipText: strings.t("tune.less")
            foreground: root.foreground
            fontFamily: root.fontFamily
            enabled: paramRow.at > 0 && !llm.tuneApplying && paramRow.stepable
            onClicked: editor.step(paramRow.modelData, -1)
          }
          Text {
            textFormat: Text.PlainText
            width: Style.space(64)
            anchors.verticalCenter: parent.verticalCenter
            horizontalAlignment: Text.AlignHCenter
            text: editor.valueText(paramRow.modelData.key, paramRow.modelData.choices[paramRow.at])
            color: paramRow.at !== paramRow.modelData.start ? root.accent : root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.bodySmall
          }
          PanelActionButton {
            iconText: "󰅂"
            tooltipText: strings.t("tune.more")
            foreground: root.foreground
            fontFamily: root.fontFamily
            enabled: paramRow.at < paramRow.modelData.choices.length - 1 && !llm.tuneApplying && paramRow.stepable
            onClicked: editor.step(paramRow.modelData, 1)
          }
        }
      }
    }

    // What the chosen context size has run at before: measured, or n/a.
    Text {
      textFormat: Text.PlainText
      width: parent.width - editor.leftPadding - editor.rightPadding
      visible: editor.chosenCtx > 0
      text: {
        if (!editor.info || editor.chosenCtx <= 0) return ""
        var tps = llm.speedAt(editor.info.id, editor.chosenCtx)
        if (tps < 0 && editor.info.speed[String(editor.chosenCtx)] !== undefined) tps = editor.info.speed[String(editor.chosenCtx)]
        return strings.t("tune.speedAt").arg(root.ctxLabel(editor.chosenCtx))
          .arg(tps >= 0 ? strings.t("model.tps").arg(Commons.I18n.formatNumber(tps, tps < 10 ? 1 : 0)) : strings.t("model.tpsNone"))
      }
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
    }

    Text {
      textFormat: Text.PlainText
      width: parent.width - editor.leftPadding - editor.rightPadding
      visible: !!editor.info && !llm.tuneApplying
      text: !editor.info ? "" : !editor.info.editable ? strings.t("tune.packaged")
        : editor.info.engine ? strings.t("tune.noteEngine") : strings.t("tune.noteRouter")
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
    }

    Text {
      textFormat: Text.PlainText
      width: parent.width - editor.leftPadding - editor.rightPadding
      visible: llm.tuneError !== ""
      text: llm.tuneError
      color: root.urgent
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      wrapMode: Text.WordWrap
    }

    Row {
      spacing: Style.space(8)
      visible: !!editor.info || llm.tuneError !== ""
      Button {
        text: editor.entry && editor.entry.engine ? strings.t("tune.applyLoad") : strings.t("tune.apply")
        bordered: true
        foreground: root.foreground
        fontFamily: root.fontFamily
        fontSize: Style.font.bodySmall
        enabled: !!editor.info && editor.dirty && !llm.tuneApplying
        onClicked: llm.applyTune(editor.changed())
      }
      Button {
        text: strings.t("tune.cancel")
        foreground: root.foreground
        fontFamily: root.fontFamily
        fontSize: Style.font.bodySmall
        enabled: !llm.tuneApplying
        onClicked: llm.closeTune()
      }
    }
  }

  component InfoPair: Row {
    property string label: ""
    property string value: ""
    property color valueColor: root.foreground
    width: parent.width
    spacing: Style.space(8)

    Text {
      id: infoLabel
      textFormat: Text.PlainText
      text: parent.label
      color: root.foreground
      opacity: 0.6
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
    }
    Text {
      textFormat: Text.PlainText
      width: parent.width - infoLabel.implicitWidth - parent.spacing
      horizontalAlignment: Text.AlignRight
      text: parent.value
      color: parent.valueColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideMiddle
    }
  }
}
