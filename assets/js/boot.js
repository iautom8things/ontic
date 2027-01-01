import {keepEarlyTaps} from "./early_tap.js"
import {answerLostTaps} from "./lost_tap.js"
import {mac} from "../../priv/parts/keys.js"

// Hints name Ctrl in place of Cmd (app.css's pc-keys variant).
if (!mac()) document.documentElement.dataset.pcKeys = ""

// Runs in the head before the first paint, so the rail draws with the width
// (ontic.web.shell.req.rail_width), the split and the fold this browser keeps
// (ontic.web.shell.req.rail_split), and the machines' fold
// (ontic.web.shell.req.machine_strip). The rail's hooks write all four.
try {
  const root = document.documentElement
  const width = Number(localStorage.getItem("ontic:rail-width"))
  if (width > 0 && Number.isFinite(width)) {
    // The bounds of Rail.width_handle/1: the toolbar, which the look sizes, and the rail take at
    // most 45 percent.
    const most = Math.round(window.innerWidth * 0.45)
    root.style.setProperty("--o-layout-side", `max(260px, min(${Math.round(width)}px, 480px, ${most}px - var(--o-sp-14)))`)
  }
  // The workbench's width, in the bounds its grip has (ontic.web.threads.req.workbench_place).
  const bench = Number(localStorage.getItem("ontic:workbench-width"))
  if (bench > 0 && Number.isFinite(bench)) root.style.setProperty("--o-wb-want", Math.min(560, Math.max(360, Math.round(bench))) + "px")
  // One card beside a thread, where two have room (ontic.web.threads.req.two_cards).
  if (localStorage.getItem("ontic:panel-cards") === "one") root.dataset.cards = "one"
  // The desk's sidebar stays away until they bring it back (ontic.web.shell.req.hide_sidebar).
  if (localStorage.getItem("ontic:sidebar") === "hidden") root.dataset.sidebar = "hidden"
  const share = Number(localStorage.getItem("ontic:rail-projects"))
  if (share > 0 && share <= 100) root.style.setProperty("--o-rail-projects", share + "%")
  if (localStorage.getItem("ontic:rail-projects-fold") === "folded") root.dataset.railProjects = "folded"
  if (localStorage.getItem("ontic:rail-machines-fold") === "folded") root.dataset.railMachines = "folded"
} catch { /* storage blocked */ }

// Update and Retry answer first, and keep their tap for themselves.
keepEarlyTaps()
answerLostTaps()
