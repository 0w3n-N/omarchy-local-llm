import QtQuick
import Quickshell.Hyprland
import qs.Commons
import qs.Commons as Commons

// A square matrix split on its diagonal, stood on its corner as a diamond: the
// diagonal runs level across the middle, the attention mask is the lower half
// and the VRAM gauge the upper half. Every cell is always drawn, lit or as a
// faint slot of the same shape, so the diamond keeps its outline in every
// state, and everything that moves does so in mirrored pairs, row by row, so
// the icon stays symmetric.
//
// Lower half (the middle row and below), bar colour: the causal attention mask
// every decoder-only transformer uses, so token i only sees tokens 0..i. Its
// rows count down from the middle line to the bottom tip.
//   stopped  — faint slots only
//   idle     — the middle row (the diagonal: each token sees only itself)
//   loading  — rows light up from the middle down as weights stream into
//              VRAM, then drain the same way, over and over
//   ready    — the full lower half
//   asleep   — the half dims and its cells draw in (weights freed)
//   thinking — autoregressive decode: a lit row walks down, its attention
//              weights flickering (mirrored), rows above settled, rows below dim
//
// Upper half — the half a causal mask hides, used as a VRAM gauge: the share of
// the card the model holds. It fills row by row upward from the middle line,
// each row from its centre outward in mirrored pairs; a partly filled pair is
// drawn smaller. Cells take a low -> mid -> high gradient in fill order, so
// the colour at the top says how full the card is as well as the count does.
// A soft glow runs through the filled cells now and then (and right away when
// the level changes). When the whole card is nearly full, every filled cell
// takes the warning colour and the glow quickens.
Item {
  id: root

  property real iconSize: Style.font.icon
  property color color: Commons.Color.foreground
  property string mode: "ready"
  property int grid: 4
  property color gaugeLow: Commons.Color.accent      // first cells to fill
  property color gaugeMid: gaugeLow                   // middle of the gradient
  property color gaugeHigh: Commons.Color.accent      // top tip
  property color gaugeWarn: Qt.lighter(gaugeHigh, 1.35) // every filled cell while the card is nearly full
  property real gauge: 0          // 0..1 share of VRAM held by the model
  property bool warn: false       // whole GPU nearly full
  property real wave: -1          // glow position, 0..1 while a sweep runs

  readonly property real aspectRatio: 1.0
  // With animations off Style.duration() is 0: show still frames, never loop.
  readonly property bool animate: Style.duration(100) > 0

  // Space between cells as a share of a cell.
  readonly property real gapRatio: 0.34
  // The diamond's width and height, a little past iconSize: its corners are
  // empty, so it reads the size a square of iconSize would. The item is sized
  // to what it draws (implicitWidth/Height), so layouts give it its full room.
  property real diamond: iconSize * 1.2

  // Lit and slot looks: [opacity, scale].
  readonly property var lit: [1, 1]
  readonly property var slot: [0.3, 0.78]

  property int step: 0
  property var weights: []      // per lower cell while thinking, mirrored pairs alike

  // Exactly the drawn extent: from the outermost cells' far corners.
  readonly property int extentPx: 2 * (grid - 1) * halfPx + cellWPx
  implicitWidth: extentPx / dpr
  implicitHeight: extentPx / dpr

  // ---- geometry: cell (r, c) of the grid sits at
  //   x = (r + c - (grid - 1)) * half,  y = (r - c) * half
  // from the centre (y grows down), each cell a square turned 45°. half and a
  // cell's width are whole device pixels and the centre is snapped, so every
  // cell lands on the same sub-pixel phase and they all render alike.
  // Snapped to the output's real scale: on a fractionally scaled monitor the
  // shell can draw at a rounded-up ratio (2 for 1.25) that the compositor then
  // shrinks, so Qt's own ratio would put cells between the screen's pixels.
  readonly property real dpr: {
    var name = Screen.name
    var monitors = Hyprland.monitors ? Hyprland.monitors.values : []
    for (var i = 0; i < monitors.length; i++)
      if (monitors[i] && monitors[i].name === name && monitors[i].scale > 0) return monitors[i].scale
    return Screen.devicePixelRatio > 0 ? Screen.devicePixelRatio : 1
  }
  readonly property real spanCells: (grid - 1) * 2 + 2 / (1 + gapRatio)   // diamond width in halves
  // Rounded down (with a little slack), so at low pixel counts the icon comes
  // out a touch under its size rather than a whole step over it.
  readonly property int halfPx: Math.max(1, Math.floor(diamond * dpr / spanCells + 0.2))
  readonly property real half: halfPx / dpr
  // a cell's width (its diagonal), whole pixels. The extent has the same parity,
  // so the centre falls on a pixel's middle for an odd width and on an edge for
  // an even one, and each cell is drawn crisp
  readonly property int cellWPx: Math.max(2, Math.round(2 * halfPx / (1 + gapRatio)))
  readonly property real cellSide: cellWPx / dpr / Math.SQRT2

  // Mirror of a cell across the vertical axis.
  function mirrorOf(r, c) { return [grid - 1 - c, grid - 1 - r] }

  // ---- the gauge's fill order: bands b = c - r (1 nearest the middle line),
  // inside a band pairs of mirrored cells from the centre outward. Each unit
  // is one pair (or the lone centre cell) and fills as one.
  readonly property var gaugeUnits: {
    var units = []
    var at = 0
    for (var b = 1; b < grid; b++) {
      var n = grid - b              // cells in the band, r = 0 .. n-1
      var mid = (n - 1) / 2
      var order = []
      for (var r = 0; r < n; r++) order.push(r)
      order.sort(function(a, z) { return Math.abs(a - mid) - Math.abs(z - mid) || a - z })
      var seen = {}
      for (var k = 0; k < order.length; k++) {
        var rr = order[k]
        if (seen[rr]) continue
        var cells = [rr * grid + rr + b]
        var mr = n - 1 - rr
        seen[rr] = true
        if (mr !== rr) { cells.push(mr * grid + mr + b); seen[mr] = true }
        units.push({ cells: cells, start: at })
        at += cells.length
      }
    }
    return units
  }
  readonly property int upperCount: grid * (grid - 1) / 2
  readonly property var unitOfCell: {
    var map = {}
    for (var u = 0; u < gaugeUnits.length; u++)
      for (var k = 0; k < gaugeUnits[u].cells.length; k++) map[gaugeUnits[u].cells[k]] = u
    return map
  }
  // Units with any fill, for the glow's path.
  readonly property int filledUnits: {
    var n = 0
    for (var u = 0; u < gaugeUnits.length; u++) if (unitAmount(u) > 0.02) n = u + 1
    return n
  }

  function mix(a, b, t) {
    return Qt.rgba(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, 1)
  }

  // Gradient colour for a fill position 0..1 (low -> mid -> high).
  function gradientAt(t) {
    return t < 0.5 ? mix(gaugeLow, gaugeMid, t * 2) : mix(gaugeMid, gaugeHigh, (t - 0.5) * 2)
  }

  // How far a gauge unit is filled, 0..1.
  function unitAmount(u) {
    var unit = gaugeUnits[u]
    return Math.max(0, Math.min(1, (gauge * upperCount - unit.start) / unit.cells.length))
  }

  // 0..1 glow on a filled unit while a sweep passes over it.
  function glowAt(u) {
    if (wave < 0 || u >= filledUnits) return 0
    var pos = wave * (filledUnits + 1.5) - 0.75
    return Math.max(0, 1 - Math.abs(u + 0.5 - pos) / 0.9)
  }

  function gaugeCellColor(index) {
    var u = unitOfCell[index]
    if (u === undefined) return gaugeLow
    var unit = gaugeUnits[u]
    var t = upperCount > 1 ? (unit.start + (unit.cells.length - 1) / 2) / (upperCount - 1) : 1
    var base = warn ? gaugeWarn : gradientAt(Math.min(1, t))
    return mix(base, Qt.rgba(1, 1, 1, 1), 0.45 * glowAt(u))
  }

  // [opacity, scale] for a gauge cell.
  function gaugeLook(index) {
    if (mode === "stopped") return [0.18, slot[1]]
    var u = unitOfCell[index]
    var amount = u === undefined ? 0 : unitAmount(u)
    if (amount <= 0.02) return slot
    // filled cells stay bright (the count is the reading); a partial pair is smaller
    return [Math.min(1, 0.75 + 0.25 * amount + 0.2 * glowAt(u)), slot[1] + (1 - slot[1]) * amount]
  }

  // Rows of the lower half: 0 = the middle line .. grid-1 = the bottom tip.
  // Loading lights rows top-down, holds, then drains top-down.
  function loadingLit(d) {
    var n = grid
    var s = step % (2 * n + 3)
    if (s <= n) return d < s
    if (s <= n + 2) return true
    return d >= s - (n + 2)
  }

  // [opacity, scale] for one cell in the current mode/step.
  function cellLook(r, c) {
    if (c > r) return gaugeLook(r * grid + c)
    var d = r - c
    switch (mode) {
    case "stopped": return [0.18, slot[1]]
    case "idle": return d === 0 ? [0.95, 1] : slot
    case "asleep": return [d === 0 ? 0.6 : 0.42, 0.8]
    case "loading":
      if (!animate) return [0.6, 1]
      return loadingLit(d) ? lit : slot
    case "thinking":
      if (!animate) return lit
      var q = step % grid
      if (d < q) return [0.78, 1]
      if (d > q) return [0.3, 0.86]
      var w = weights[r * grid + c]
      return [w === undefined ? 1 : w, 1]
    default: return lit   // ready
    }
  }

  function rerollRow(d) {
    // Random attention weights for row d (cells with r - c = d), alike in
    // mirrored pairs and max-normalised so the strongest is fully lit (like a
    // softmax peak).
    var w = weights.slice()
    if (w.length !== grid * grid) { w = []; for (var k = 0; k < grid * grid; k++) w.push(0.75) }
    var raw = {}
    var peak = 0
    var c, r, m, key
    for (c = 0; c + d < grid; c++) {
      r = c + d
      m = mirrorOf(r, c)
      key = Math.min(r * grid + c, m[0] * grid + m[1])
      if (raw[key] === undefined) { raw[key] = 0.2 + Math.pow(Math.random(), 1.4); peak = Math.max(peak, raw[key]) }
    }
    for (c = 0; c + d < grid; c++) {
      r = c + d
      m = mirrorOf(r, c)
      key = Math.min(r * grid + c, m[0] * grid + m[1])
      w[r * grid + c] = 0.35 + 0.65 * raw[key] / peak
    }
    weights = w
  }

  onModeChanged: { step = 0; if (mode === "thinking") rerollRow(0) }

  // The glow: one sweep through the filled cells, then a rest. It runs only
  // while something is in VRAM and animations are on.
  SequentialAnimation {
    id: sweep
    running: root.animate && root.mode !== "stopped" && root.gauge > 0.01
    loops: Animation.Infinite
    NumberAnimation { target: root; property: "wave"; from: 0; to: 1; duration: root.warn ? 900 : 1500; easing.type: Easing.InOutSine }
    PropertyAction { target: root; property: "wave"; value: -1 }
    PauseAnimation { duration: root.warn ? 1200 : 3500 }
    onRunningChanged: if (!running) root.wave = -1
  }
  // A new level gets a sweep right away, so the change is easy to notice.
  onGaugeChanged: if (sweep.running && Math.abs(gauge - _shownGauge) > 0.02) { _shownGauge = gauge; sweep.restart() }
  property real _shownGauge: 0

  Timer {
    running: root.animate && (root.mode === "thinking" || root.mode === "loading")
    interval: root.mode === "thinking" ? 170 : 115
    repeat: true
    onTriggered: {
      root.step += 1
      if (root.mode === "thinking") root.rerollRow(root.step % root.grid)
    }
  }

  Item {
    id: matrix
    anchors.fill: parent
    readonly property real cx: root.extentPx / 2 / root.dpr
    readonly property real cy: root.extentPx / 2 / root.dpr

    Repeater {
      model: root.grid * root.grid

      Rectangle {
        id: cellItem
        required property int index
        readonly property int row: Math.floor(index / root.grid)
        readonly property int col: index % root.grid
        readonly property bool upper: col > row
        readonly property var look: root.cellLook(row, col)

        // mask below the middle line, gauge above it
        x: matrix.cx + (row + col - (root.grid - 1)) * root.half - width / 2
        y: matrix.cy + (row - col) * root.half - height / 2
        width: root.cellSide
        height: root.cellSide
        rotation: 45
        radius: root.cellSide * 0.22
        antialiasing: true
        color: upper ? root.gaugeCellColor(index) : root.color
        opacity: look[0]
        scale: look[1]

        // smoothing would smear the moving glow, so gauge cells skip it mid-sweep
        Behavior on opacity { enabled: !(cellItem.upper && root.wave >= 0); NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic } }
        Behavior on scale { NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }
        Behavior on color { enabled: !(cellItem.upper && root.wave >= 0); ColorAnimation { duration: Style.duration(180) } }
      }
    }
  }
}
