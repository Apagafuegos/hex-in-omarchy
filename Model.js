function optionIndex(options, value) {
  var target = String(value === undefined || value === null ? "" : value)
  for (var i = 0; i < (options || []).length; i++) {
    if (String(options[i].value) === target) return i
  }
  return -1
}

function parseStatus(raw) {
  try {
    var parsed = JSON.parse(String(raw || "").trim())
    return parsed && typeof parsed === "object" ? parsed : { ok: false }
  } catch (e) {
    return { ok: false, lastError: "Could not read Hex status" }
  }
}

function phaseLabel(phase) {
  var p = String(phase || "").toLowerCase()
  if (p === "recording" || p === "listening") return "Recording"
  if (p === "transcribing" || p === "processing" || p === "pasting") return "Processing"
  return ""
}

function isWarmingPhase(phase) {
  var p = String(phase || "").toLowerCase()
  return p === "warming" || p === "preparing" || p === "loading" || p === "downloading"
}

function heroSubtitle(running, powerOn, powerBusy, phase, modelName, backendKind) {
  if ((powerBusy && powerOn) || isWarmingPhase(phase)) return "Starting up"
  if (!powerOn || !running) return "Off"
  var parts = []
  if (modelName) parts.push(String(modelName))
  if (backendKind) parts.push(String(backendKind))
  return parts.length > 0 ? parts.join(" · ") : "Ready"
}

function seconds(value) {
  var n = Number(value)
  if (!isFinite(n) || n <= 0) return ""
  return n < 10 ? n.toFixed(1) + "s" : Math.round(n) + "s"
}

function ago(createdAt, nowSec) {
  var then = Number(createdAt)
  if (!isFinite(then) || then <= 0) return ""
  var delta = Math.max(0, Math.floor(nowSec - then))
  if (delta < 60) return "just now"
  if (delta < 3600) return Math.floor(delta / 60) + "m ago"
  if (delta < 86400) return Math.floor(delta / 3600) + "h ago"
  return Math.floor(delta / 86400) + "d ago"
}

function statsLine(last) {
  if (!last) return ""
  var parts = []
  var words = Number(last.words || 0)
  if (words > 0) parts.push(words + (words === 1 ? " word" : " words"))
  var audio = seconds(last.audioSeconds)
  if (audio) parts.push(audio)
  return parts.join(" · ")
}

// Neutralize HTML/rich-text markup before handing any dynamic string to a
// shared component whose Text.textFormat the plugin cannot control (e.g.
// PanelToolTip).
function plainText(value) {
  return String(value === undefined || value === null ? "" : value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
}

if (typeof module !== "undefined") {
  module.exports = {
    optionIndex: optionIndex,
    parseStatus: parseStatus,
    phaseLabel: phaseLabel,
    isWarmingPhase: isWarmingPhase,
    heroSubtitle: heroSubtitle,
    seconds: seconds,
    ago: ago,
    statsLine: statsLine,
    plainText: plainText
  }
}
