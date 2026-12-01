import QtQuick
import Quickshell
import "Model.js" as Model

Scope {
  id: root

  QtObject {
    id: fakeBar
    property color foreground: "#e6e6e6"
    property color urgent: "#ff5555"
    property string fontFamily: "monospace"
    property bool vertical: false
    property bool centerSectionRevealHeld: false
    property bool centerHoverRevealSuppressed: false
    function setCenterHoverRevealSuppressed(v) { centerHoverRevealSuppressed = v }
  }

  BarPanel {
    id: widget
    bar: fakeBar
  }

  Timer {
    interval: 150
    running: true
    repeat: false
    onTriggered: runChecks()
  }

  function runChecks() {
    var failed = 0
    function check(name, cond) {
      if (cond) {
        console.log("ok " + name)
      } else {
        console.log("FAIL " + name)
        failed++
      }
    }

    var svc = widget.service
    svc.serviceControl = "/bin/true"
    svc.cli = "/bin/true"

    // 1. Apply running snapshot with history and verify rows
    var runningPayload = JSON.stringify({
      ok: true,
      running: true,
      phase: "idle",
      appVersion: "3.5.2",
      model: "cohere_transcribe",
      modelName: "Cohere Transcribe",
      models: [
        { value: "cohere_transcribe", label: "Cohere Transcribe", caption: "2.4 GB · 14 languages" },
        { value: "parakeet_unified_en", label: "Parakeet Unified English", caption: "731 MB · English" }
      ],
      language: "es",
      languageLabel: "Spanish",
      languages: [
        { value: "en", label: "English" },
        { value: "es", label: "Spanish" }
      ],
      microphone: "",
      microphones: [
        { value: "", label: "System default" },
        { value: "G321 LIGHTSPEED, USB Audio", label: "G321 LIGHTSPEED, USB Audio" }
      ],
      audioBehavior: "do_nothing",
      audioBehaviorOptions: [
        { value: "do_nothing", label: "Do nothing" },
        { value: "mute", label: "Mute" }
      ],
      styleEnabled: false,
      style: "polished",
      styles: [
        { value: "polished", label: "Polished" },
        { value: "casual", label: "Casual" }
      ],
      backendKind: "Vulkan",
      last: {
        text: '<img src="https://example.invalid/x"> hola',
        truncated: false,
        words: 3,
        audioSeconds: 2.1,
        createdAt: Math.floor(Date.now() / 1000) - 90
      }
    })

    svc.applyStatus(runningPayload, 10)
    check("running state applied", svc.running === true && svc.model === "cohere_transcribe" && svc.language === "es")
    check("rows include history card when running",
      JSON.stringify(widget.rows) === JSON.stringify(["power", "model", "language", "microphone", "audio", "dictate", "last", "history", "modes", "settings"]))

    // 2. Stale snapshot does not overwrite settled optimistic edits
    svc._settledAfter = 20
    svc.language = "en"
    svc.applyStatus(runningPayload, 15)
    check("stale snapshot rejected for editable settings", svc.language === "en")

    // 3. Power switch optimistic hold resists contradictory snapshot
    svc._desiredRunning = 0
    check("powerOn reflects desired off immediately", svc.powerOn === false && svc.powerBusy === true)
    svc.applyStatus(runningPayload, 25)
    check("power switch stays off while daemon still shutting down", svc.powerOn === false && svc.powerBusy === true)

    var stoppedPayload = JSON.stringify({
      ok: true,
      running: false,
      phase: "off",
      last: null
    })
    svc.applyStatus(stoppedPayload, 26)
    check("power switch settles once daemon reports off", svc.powerOn === false && svc.powerBusy === false)
    check("rows collapse to power and settings when off",
      JSON.stringify(widget.rows) === JSON.stringify(["power", "settings"]))

    // 4. Style row appears only when styleEnabled is true
    var stylePayload = JSON.parse(runningPayload)
    stylePayload.styleEnabled = true
    stylePayload.last = null
    svc._settledAfter = 0
    svc.applyStatus(JSON.stringify(stylePayload), 30)
    check("style row appears when enabled and last omitted when null",
      JSON.stringify(widget.rows) === JSON.stringify(["power", "model", "language", "style", "microphone", "audio", "dictate", "history", "modes", "settings"]))

    // 5. Subpage keyboard navigation + model footer action
    widget.openPage("model", false)
    check("openPage selects current model index", widget.page === "model" && widget.rowIndex === 0)
    widget.moveCursor(0, 1)
    check("moveCursor advances to second model", widget.rowIndex === 1)
    widget.moveCursor(0, 1)
    check("moveCursor reaches Manage models footer row", widget.rowIndex === 2)
    widget.moveCursor(-1, 0)
    check("left key leaves choice page back to model row", widget.page === "" && widget.rows[widget.rowIndex] === "model")

    // 6. Fast status recording phase updates liveState
    svc.applyFastStatus(JSON.stringify({ ok: true, fast: true, running: true, phase: "recording" }), 35)
    check("recording phase sets liveState", widget.liveState !== "")

    // 7. Dynamic tooltip markup neutralization helper
    var escaped = Model.plainText('<img src="https://example.invalid/t">&<b>hi</b>')
    check("plainText escapes markup characters", escaped.indexOf("<") === -1 && escaped.indexOf("&lt;img") === 0)

    if (failed === 0) console.log("ALL OK")
    else console.log(failed + " FAILED")
  }
}
