import QtQuick
import Quickshell
import Quickshell.Io
import "Model.js" as Model

Item {
  id: root

  readonly property string pluginDir: decodeURIComponent(String(Qt.resolvedUrl(".")).replace(/^file:\/\//, "")).replace(/\/$/, "")
  readonly property string helperPath: pluginDir + "/status.py"

  property bool running: false
  property string phase: "off"
  property string appVersion: ""
  property string model: ""
  property string modelName: ""
  property var models: []
  property string language: ""
  property string languageLabel: ""
  property var languages: []
  property string microphone: ""
  property var microphones: []
  property string audioBehavior: "do_nothing"
  property var audioBehaviorOptions: []
  property bool styleEnabled: false
  property string style: "polished"
  property var styles: []
  property string shortcutMode: "toggle"
  property var shortcutModes: []
  property string backendKind: ""
  property string backendDevice: ""
  property var last: null

  property string actionStatus: ""
  property bool actionIsError: false
  property bool copied: false

  property string cli: Quickshell.env("HOME") + "/.local/bin/hex"
  property string serviceUnit: "hex.service"
  // Replaced by the QML test harness so tests never touch systemd.
  property string serviceControl: "systemctl"

  property int _snapshotSeq: 0
  property int _inFlightSnapshot: 0
  property int _inFlightFastSnapshot: 0
  property int _settledAfter: 0
  property bool _refreshAgain: false
  property string _lastObservedPhase: ""

  // Power switch state: -1 follows the daemon; 0/1 holds the requested state
  // until a snapshot confirms it, preventing knob bounce from in-flight polls.
  property int _desiredRunning: -1
  readonly property bool powerOn: _desiredRunning === -1 ? running : _desiredRunning === 1
  readonly property bool powerBusy: _desiredRunning !== -1
  readonly property bool warming: running && Model.isWarmingPhase(phase)
  readonly property bool busyPhase: running && (phase === "recording" || phase === "processing")

  property var _queue: []
  readonly property bool writing: changeProcess.running || _queue.length > 0

  function _same(a, b) { return JSON.stringify(a) === JSON.stringify(b) }

  function refresh() {
    if (pluginDir === "") return
    if (statusProcess.running) { _refreshAgain = true; return }
    _inFlightSnapshot = ++_snapshotSeq
    statusProcess.running = true
  }

  function refreshFast() {
    if (pluginDir === "" || statusProcess.running || fastStatusProcess.running) return
    _inFlightFastSnapshot = ++_snapshotSeq
    fastStatusProcess.running = true
  }

  function applyFastStatus(raw, snapshot) {
    var parsed = Model.parseStatus(raw)
    if (!parsed.ok) return
    var prevPhase = _lastObservedPhase
    var wasRunning = running

    running = parsed.running === true
    if (parsed.cli) cli = String(parsed.cli)
    if (parsed.serviceUnit) serviceUnit = String(parsed.serviceUnit)
    phase = String(parsed.phase || (running ? "idle" : "off"))
    _lastObservedPhase = phase
    _settlePower()

    // When a dictation finishes or the daemon comes back up, pull a full snapshot
    // so history, models, and languages refresh.
    if ((!wasRunning && running) || ((prevPhase === "recording" || prevPhase === "processing") && phase === "idle")) {
      refresh()
      return
    }

    if (writing || snapshot <= _settledAfter) return
    if (running) {
      if (parsed.model) model = String(parsed.model)
      if (parsed.modelName) modelName = String(parsed.modelName)
      if (parsed.language) language = String(parsed.language)
      if (parsed.languageLabel) languageLabel = String(parsed.languageLabel)
      if (parsed.backendKind !== undefined) backendKind = String(parsed.backendKind || "")
      if (parsed.backendDevice !== undefined) backendDevice = String(parsed.backendDevice || "")
    }
  }

  function applyStatus(raw, snapshot) {
    var parsed = Model.parseStatus(raw)
    if (!parsed.ok) return

    running = parsed.running === true
    if (parsed.cli) cli = String(parsed.cli)
    if (parsed.serviceUnit) serviceUnit = String(parsed.serviceUnit)
    phase = String(parsed.phase || (running ? "idle" : "off"))
    _lastObservedPhase = phase
    appVersion = String(parsed.appVersion || "")
    if (!_same(last, parsed.last || null)) last = parsed.last || null
    _settlePower()

    if (writing || snapshot <= _settledAfter) return

    model = String(parsed.model || "")
    modelName = String(parsed.modelName || "")
    if (!_same(models, parsed.models || [])) models = parsed.models || []
    language = String(parsed.language || "")
    languageLabel = String(parsed.languageLabel || "")
    if (!_same(languages, parsed.languages || [])) languages = parsed.languages || []
    microphone = String(parsed.microphone || "")
    if (!_same(microphones, parsed.microphones || [])) microphones = parsed.microphones || []
    audioBehavior = String(parsed.audioBehavior || "do_nothing")
    if (!_same(audioBehaviorOptions, parsed.audioBehaviorOptions || [])) audioBehaviorOptions = parsed.audioBehaviorOptions || []
    styleEnabled = parsed.styleEnabled === true
    style = String(parsed.style || "polished")
    if (!_same(styles, parsed.styles || [])) styles = parsed.styles || []
    shortcutMode = String(parsed.shortcutMode || "toggle")
    if (!_same(shortcutModes, parsed.shortcutModes || [])) shortcutModes = parsed.shortcutModes || []
    backendKind = String(parsed.backendKind || "")
    backendDevice = String(parsed.backendDevice || "")
  }

  // ---- Power ----------------------------------------------------------------

  function setPower(on) {
    if (powerBusy || powerProcess.running) return
    _desiredRunning = on ? 1 : 0
    powerProcess.command = on
      ? ["sh", "-c", '"$0" --user reset-failed "$1" 2>/dev/null; exec "$0" --user start "$1"',
         serviceControl, serviceUnit]
      : [serviceControl, "--user", "stop", serviceUnit]
    powerProcess.running = true
    powerDeadline.restart()
  }

  function togglePower() { setPower(!powerOn) }

  function _settlePower() {
    if (_desiredRunning === -1 || running !== (_desiredRunning === 1)) return
    _desiredRunning = -1
    powerDeadline.stop()
  }

  // ---- Queued settings mutations --------------------------------------------

  function change(args, key) {
    _queue = _queue.filter(function(entry) { return entry.key !== key })
      .concat([{ argv: args.slice(), key: key }])
    _next()
  }

  function _next() {
    if (changeProcess.running || _queue.length === 0) return
    var entry = _queue[0]
    _queue = _queue.slice(1)
    changeProcess.command = [cli].concat(entry.argv)
    changeProcess.running = true
  }

  function setModel(value) {
    if (value === model || !value) return
    model = value
    var idx = Model.optionIndex(models, value)
    if (idx >= 0) modelName = String(models[idx].label)
    change(["model", "use", value], "model")
  }

  function setLanguage(value) {
    if (value === language || !value || !model) return
    language = value
    var idx = Model.optionIndex(languages, value)
    if (idx >= 0) languageLabel = String(languages[idx].label)
    change(["model", "use", model, "--language", value], "language")
  }

  function setMicrophone(value) {
    var clean = String(value || "")
    if (clean === microphone) return
    microphone = clean
    change(["settings", "set", "microphone", clean === "" ? "none" : clean], "microphone")
  }

  function setAudioBehavior(value) {
    if (value === audioBehavior || !value) return
    audioBehavior = value
    change(["settings", "set", "recording_audio_behavior", value], "audio")
  }

  function setStyle(value) {
    if (value === style || !value) return
    style = value
    change(["settings", "set", "labs.dictation_style_choice", value], "style")
  }

  function setShortcutMode(value) {
    if (value === shortcutMode || !value) return
    shortcutMode = value
    change(["settings", "set", "shortcut_mode", value], "shortcutMode")
  }

  // ---- Dictation & window actions -------------------------------------------

  function toggleDictation() {
    if (!running) {
      setPower(true)
      return
    }
    change(["dictation", "toggle"], "dictation")
  }

  function cancelDictation() {
    if (!running) return
    change(["dictation", "cancel"], "dictation")
  }

  function openWindow(pane) {
    var args = [cli, "window", "show"]
    if (pane) args.push(String(pane))
    Quickshell.execDetached(args)
  }

  function flash(message, error) {
    actionStatus = String(message || "")
    actionIsError = error === true
    actionStatusTimer.restart()
  }

  function copyLast() {
    if (!last || !last.text) return
    // Always copy via the helper, which feeds wl-copy over stdin so the
    // transcript never appears in process arguments (visible in /proc).
    Quickshell.execDetached(["python3", helperPath, "--copy-last"])
    copied = true
    copiedTimer.restart()
  }

  function pasteLast(flashMessage) {
    if (!running) return
    Quickshell.execDetached([cli, "paste-last"])
    if (flashMessage) flash(flashMessage, false)
  }

  // ---- Timers & processes ---------------------------------------------------

  Timer {
    id: copiedTimer
    interval: 1500
    onTriggered: root.copied = false
  }

  Timer {
    id: actionStatusTimer
    interval: 4000
    onTriggered: root.actionStatus = ""
  }

  // Poll quickly while starting/stopping, warming a model, or actively dictating.
  Timer {
    interval: 450
    repeat: true
    running: (root.powerBusy || root.warming || root.busyPhase) && !powerProcess.running
    onTriggered: root.powerBusy ? root.refresh() : root.refreshFast()
  }

  Timer {
    id: powerDeadline
    interval: 15000
    onTriggered: {
      if (root._desiredRunning === -1) return
      root._desiredRunning = -1
      root.refresh()
    }
  }

  Process {
    id: powerProcess
    onExited: function(exitCode) {
      if (exitCode !== 0 && root._desiredRunning !== -1) {
        root._desiredRunning = -1
        powerDeadline.stop()
      }
      root.refresh()
    }
  }

  Process {
    id: changeProcess
    stderr: StdioCollector {
      id: changeStderr
      waitForEnd: true
    }
    onExited: function(exitCode) {
      root._settledAfter = root._snapshotSeq
      if (exitCode !== 0) {
        var message = String(changeStderr.text || "").trim().split("\n").pop()
          .replace(/^hex:\s*/i, "").replace(/^Error:\s*/i, "")
        root.flash(message || "Could not change the setting", true)
      }
      if (root._queue.length > 0) root._next()
      else root.refresh()
    }
  }

  Process {
    id: statusProcess
    command: ["python3", root.helperPath]
    stdout: StdioCollector {
      id: statusStdout
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode === 0) root.applyStatus(statusStdout.text, root._inFlightSnapshot)
      if (root._refreshAgain) { root._refreshAgain = false; root.refresh() }
    }
  }

  Process {
    id: fastStatusProcess
    command: ["python3", root.helperPath, "--fast"]
    stdout: StdioCollector {
      id: fastStatusStdout
      waitForEnd: true
    }
    onExited: function(exitCode) {
      if (exitCode === 0) root.applyFastStatus(fastStatusStdout.text, root._inFlightFastSnapshot)
    }
  }
}
