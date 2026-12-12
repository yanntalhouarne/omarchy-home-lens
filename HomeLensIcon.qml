import QtQuick

// Procedural monochrome smart-home roofline + central lens node emblem
// that scales crisply at any HiDPI bar size and follows Omarchy theme colors live.
Canvas {
  id: root
  property color iconColor: "#ffffff"

  implicitWidth: 16
  implicitHeight: 16
  antialiasing: true
  renderStrategy: Canvas.Cooperative

  onIconColorChanged: requestPaint()
  onWidthChanged: requestPaint()
  onHeightChanged: requestPaint()

  onPaint: {
    var ctx = getContext("2d")
    ctx.reset()
    var w = width
    var h = height
    if (w <= 0 || h <= 0) return

    var s = Math.min(w, h)
    var ox = (w - s) / 2
    var oy = (h - s) / 2
    var lw = Math.max(1.4, s * 0.115)

    ctx.strokeStyle = iconColor
    ctx.fillStyle = iconColor
    ctx.lineWidth = lw
    ctx.lineCap = "round"
    ctx.lineJoin = "round"

    // Crisp pitched roofline
    ctx.beginPath()
    ctx.moveTo(ox + s * 0.13, oy + s * 0.49)
    ctx.lineTo(ox + s * 0.50, oy + s * 0.16)
    ctx.lineTo(ox + s * 0.87, oy + s * 0.49)
    ctx.stroke()

    // House walls & base
    ctx.beginPath()
    ctx.moveTo(ox + s * 0.24, oy + s * 0.44)
    ctx.lineTo(ox + s * 0.24, oy + s * 0.84)
    ctx.lineTo(ox + s * 0.76, oy + s * 0.84)
    ctx.lineTo(ox + s * 0.76, oy + s * 0.44)
    ctx.stroke()

    // Smart hub stem & central glowing lens node
    ctx.lineWidth = Math.max(1.1, s * 0.085)
    ctx.beginPath()
    ctx.moveTo(ox + s * 0.50, oy + s * 0.84)
    ctx.lineTo(ox + s * 0.50, oy + s * 0.57)
    ctx.stroke()

    ctx.beginPath()
    ctx.arc(ox + s * 0.50, oy + s * 0.55, s * 0.105, 0, Math.PI * 2)
    ctx.fill()
  }
}
