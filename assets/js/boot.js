import {keepEarlyTaps} from "./early_tap.js"

// Runs in the head before the first paint, so the rail draws with the width
// (ontic.web.shell.req.rail_width), the split and the fold this browser keeps
// (ontic.web.shell.req.rail_split). The rail's hooks write all three.
try {
  const root = document.documentElement
  const width = Number(localStorage.getItem("ontic:rail-width"))
  if (width > 0) {
    // The bounds of Rail.width_handle/1: the 56 px toolbar and the rail take at most 45 percent.
    const most = Math.min(480, window.innerWidth * 0.45 - 56)
    root.style.setProperty("--o-layout-side", Math.round(Math.max(260, Math.min(width, most))) + "px")
  }
  const share = Number(localStorage.getItem("ontic:rail-projects"))
  if (share > 0 && share <= 100) root.style.setProperty("--o-rail-projects", share + "%")
  if (localStorage.getItem("ontic:rail-projects-fold") === "folded") root.dataset.railProjects = "folded"
} catch { /* storage blocked */ }

keepEarlyTaps()
