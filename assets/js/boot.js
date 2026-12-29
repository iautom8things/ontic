import {keepEarlyTaps} from "./early_tap.js"

// Runs in the head before the first paint, so the rail draws with the split and the fold this
// browser keeps (ontic.web.shell.req.rail_split). The rail's hooks write both.
try {
  const root = document.documentElement
  const share = Number(localStorage.getItem("ontic:rail-projects"))
  if (share > 0 && share <= 100) root.style.setProperty("--o-rail-projects", share + "%")
  if (localStorage.getItem("ontic:rail-projects-fold") === "folded") root.dataset.railProjects = "folded"
} catch { /* storage blocked */ }

keepEarlyTaps()
