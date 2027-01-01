// A swipe with a finger or on a trackpad turns to the next tab of the panel beside a thread
// (ontic.web.threads.req.panel_swipe). It presses that tab, so it does what a tap on it does.

// What moves sideways itself, or is drawn and written on, keeps its own touches. A diff scrolls its
// lines, and a widget's frame never tells the page of a touch in it.
const OWN = "input, textarea, select, [contenteditable=true], canvas, iframe, .o-chart, [role=slider], [role=separator], #diff-sheet"
const PANEL = "#thread-workbench, .o-inspector"
// The browser goes back with a swipe from the edge of the screen.
const EDGE = 32
const FINGER = 56, TRACKPAD = 90
// The wheel runs on after the fingers left. Its next turn starts once it was still.
const STILL_MS = 180

const seen = el => !!el?.checkVisibility?.({visibilityProperty: true})

const sideways = (el, panel) => {
  for (; el && el !== panel; el = el.parentElement)
    if (el.scrollWidth > el.clientWidth + 1 && /auto|scroll/.test(getComputedStyle(el).overflowX)) return true
  return false
}

// The tabs that a swipe over `target` turns through, or none.
const tabsAt = target => {
  const panel = target instanceof Element && target.closest(PANEL)
  if (!panel || target.closest(OWN) || sideways(target, panel)) return []
  const row = [...panel.querySelectorAll(".o-panel-tabs"), document.getElementById("panel-tabs")].find(seen)
  if (!row) return []
  const tabs = [...row.querySelectorAll("button")].filter(seen)
  // A second card has no tabs, and those of the first lead to it and not through it.
  const second = [...document.querySelectorAll(".o-inspector")].find(seen)
  const first = document.querySelector("#thread-workbench:not([data-under])")
  if (!second || !seen(first) || row.id !== "panel-tabs") return tabs
  return panel === first ? tabs.filter(tab => ["work", "decisions"].includes(tab.dataset.value)) : []
}

const turn = (tabs, by) => tabs[tabs.findIndex(tab => tab.ariaChecked === "true") + by]?.click()

export const swipeTabs = () => {
  const gone = new AbortController(), on = (name, act) => document.addEventListener(name, act, {passive: true, signal: gone.signal})

  let touch = null
  on("touchstart", e => {
    const {clientX: x, clientY: y} = e.touches[0]
    const tabs = e.touches.length > 1 || x < EDGE || x > innerWidth - EDGE ? [] : tabsAt(e.target)
    touch = tabs.length ? {x, y, tabs} : null
  })
  on("touchmove", e => {
    if (!touch) return
    const x = e.touches[0].clientX - touch.x, y = e.touches[0].clientY - touch.y
    // It scrolls, zooms, or moves the end of a selection.
    if (e.touches.length > 1 || Math.abs(y) > Math.max(16, Math.abs(x) / 2) || !getSelection().isCollapsed) return touch = null
    if (Math.abs(x) < FINGER) return
    turn(touch.tabs, x < 0 ? 1 : -1)
    touch = null
  })

  let run = null
  on("wheel", e => {
    if (run && e.timeStamp - run.at > STILL_MS) run = null
    if (run) run.at = e.timeStamp
    if (Math.abs(e.deltaX) <= Math.abs(e.deltaY) || e.shiftKey || e.ctrlKey) return
    run ||= {at: e.timeStamp, way: 0, tabs: tabsAt(e.target)}
    if (!run.tabs.length) return
    run.way += e.deltaX
    if (Math.abs(run.way) < TRACKPAD) return
    turn(run.tabs, run.way > 0 ? 1 : -1)
    run.tabs = []
  })

  return () => gone.abort()
}
