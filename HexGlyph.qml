import QtQuick
import qs.Commons
import qs.Commons as Commons

// Native vector rendering of Hex's nested-hexagon mark (from anomaly.hex-symbolic.svg)
// with an optional live status marker dot for recording, processing, and warming states.
Item {
  id: root

  property real size: Style.font.icon
  property color color: Commons.Color.foreground
  property string phase: "idle"
  property bool active: true
  property bool showMarker: true

  readonly property bool isRecording: phase === "recording" || phase === "listening"
  readonly property bool isProcessing: phase === "transcribing" || phase === "processing" || phase === "pasting"
  readonly property bool isWarming: phase === "warming" || phase === "preparing" || phase === "loading" || phase === "downloading"
  readonly property bool hasMarker: showMarker && active && (isRecording || isProcessing || isWarming)

  implicitWidth: size
  implicitHeight: size
  width: size
  height: size

  onColorChanged: canvas.requestPaint()
  onSizeChanged: canvas.requestPaint()
  onVisibleChanged: if (visible) canvas.requestPaint()

  Canvas {
    id: canvas
    anchors.fill: parent
    antialiasing: true
    renderStrategy: Canvas.Cooperative

    onPaint: {
      var ctx = getContext("2d")
      ctx.reset()
      ctx.clearRect(0, 0, width, height)
      if (width <= 0 || height <= 0) return

      var scaleX = width / 32.0
      var scaleY = height / 32.0
      ctx.save()
      ctx.scale(scaleX, scaleY)
      ctx.fillStyle = root.color

      function poly(pts, close) {
        ctx.moveTo(pts[0][0], pts[0][1])
        for (var i = 1; i < pts.length; i++) ctx.lineTo(pts[i][0], pts[i][1])
        if (close !== false) ctx.closePath()
      }

      // Outer hexagon ring (even-odd via reversed inner winding)
      ctx.beginPath()
      poly([
        [16.0, 0.319], [29.58, 8.159], [29.58, 23.841],
        [16.0, 31.681], [2.42, 23.841], [2.42, 8.159]
      ])
      poly([
        [16.0, 2.282], [4.12, 9.141], [4.12, 22.859],
        [16.0, 29.718], [27.88, 22.859], [27.88, 9.141]
      ])
      ctx.fill()

      // Middle hexagon ring
      ctx.beginPath()
      poly([
        [16.0, 5.619], [24.99, 10.809], [24.99, 21.191],
        [16.0, 26.381], [7.01, 21.191], [7.01, 10.809]
      ])
      poly([
        [16.0, 7.582], [8.71, 11.791], [8.71, 20.209],
        [16.0, 24.418], [23.29, 20.209], [23.29, 11.791]
      ])
      ctx.fill()

      // Solid hexagonal core
      ctx.beginPath()
      poly([
        [16.0, 11.3], [20.07, 13.65], [20.07, 18.35],
        [16.0, 20.7], [11.93, 18.35], [11.93, 13.65]
      ])
      ctx.fill()

      ctx.restore()
    }
  }

  // Status dot pinned at the bottom-right corner while recording, processing, or warming.
  Rectangle {
    id: statusDot
    visible: root.hasMarker
    width: Math.max(5, Math.round(root.size * 0.34))
    height: width
    radius: width / 2
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.rightMargin: -1
    anchors.bottomMargin: -1
    color: root.isRecording
      ? Commons.Color.urgent
      : (root.isProcessing ? Commons.Color.accent : Qt.darker(root.color, 1.35))
    border.width: 1
    border.color: Commons.Color.background

    SequentialAnimation on opacity {
      running: root.hasMarker && root.visible && Style.duration(900) > 0
      loops: Animation.Infinite
      NumberAnimation { from: 1.0; to: 0.35; duration: Style.duration(700); easing.type: Easing.OutCubic }
      NumberAnimation { from: 0.35; to: 1.0; duration: Style.duration(700); easing.type: Easing.OutCubic }
    }
  }
}
