// A swipe with a finger or on a trackpad turns to the next tab of the panel beside a thread
// (ontic.web.threads.req.panel_swipe). It presses that tab, so it does what a tap on it does. Under a
// finger the two tabs move with it (panel_slide.js).

import {panelSlide} from "@/js/panel_slide.js"

// What moves sideways itself, or is drawn and written on, keeps its own touches. A diff scrolls its
// lines, and a widget's frame never tells the page of a touch in it.
const OWN = "input, textarea, select, [contenteditable=true], canvas, iframe, .o-chart, [role=slider], [role=separator], #diff-sheet"
const PANEL = "#thread-workbench, .o-inspector"
// The browser goes back with a swipe from the edge of the screen.
const EDGE = 32
const FINGER = 56, TRACKPAD = 90
// From here on a finger goes sideways, and this far in its last moments it flicks.
const SLOP = 10, FLICK = 20, FLICK_MS = 100
// The wheel runs on after the fingers left. Its next turn starts once it was still.
const STILL_MS = 300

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

const beside = (tabs, by) => {
  const lit = tabs.findIndex(tab => tab.ariaChecked === "true")
  return lit < 0 ? undefined : tabs[lit + by]
}

export const swipeTabs = () => {
  const gone = new AbortController(), on = (name, act) => document.addEventListener(name, act, {passive: true, signal: gone.signal})

  // A finger moves the tabs with it. It turns to the next one from a third of the width, or with a
  // flick, and else they go back. With reduced motion nothing moves, and the tab changes at once.
  const slide = panelSlide()
  let touch = null
  const still = () => matchMedia("(prefers-reduced-motion: reduce)").matches
  on("touchstart", e => {
    if (touch?.by) slide.end(null)
    const {clientX: x, clientY: y} = e.touches[0]
    const on = e.touches.length === 1 && x >= EDGE && x <= innerWidth - EDGE && (slide.over(e.target) || tabsAt(e.target).length)
    touch = on ? {x, y, path: [{x, at: e.timeStamp}]} : null
  })
  on("touchmove", e => {
    if (!touch) return
    const now = e.touches[0].clientX, x = now - touch.x, y = e.touches[0].clientY - touch.y
    if (!touch.by) {
      // It scrolls, zooms, or moves the end of a selection.
      if (e.touches.length > 1 || Math.abs(y) > Math.max(16, Math.abs(x) / 2) || !getSelection().isCollapsed) return touch = null
      if (Math.abs(x) < (still() ? FINGER : SLOP)) return
      touch.by = x < 0 ? 1 : -1
      touch.next = beside(tabsAt(slide.open()), touch.by)
      if (still()) {
        touch.next?.click()
        return touch = null
      }
      touch.from = x
      slide.start(touch.next, touch.by)
    }
    touch.path = [...touch.path.filter(p => e.timeStamp - p.at < FLICK_MS), {x: now, at: e.timeStamp}]
    slide.move(x - touch.from)
  })
  const lift = on => () => {
    if (touch?.by) {
      const last = touch.path.at(-1), way = (touch.x - last.x) * touch.by, late = (touch.path[0].x - last.x) * touch.by
      const turns = on && way >= FINGER && (late > FLICK || (late >= 0 && way > innerWidth / 3))
      slide.end(turns ? touch.next : null)
    }
    touch = null
  }
  on("touchend", lift(true))
  on("touchcancel", lift(false))
  // A tab they tap leaves its picture too, for the swipe that comes back to it.
  on("click", e => {
    const tab = e.target.closest?.(".o-phone-tabs button")
    if (tab && seen(tab)) slide.keep(tab.closest(".o-phone-tabs").querySelector("[aria-checked=true]")?.dataset.value)
  })

  // Two fingers sideways are also the browser's Back and Forward. Where a tab lies that way the
  // panel takes the whole swipe, from its first event until the wheel is still. Where none does the
  // browser keeps it.
  let run = null
  const wheel = e => {
    if (run && e.timeStamp - run.at > STILL_MS) run = null
    if (run) run.at = e.timeStamp
    if (Math.abs(e.deltaX) <= Math.abs(e.deltaY) || e.shiftKey || e.ctrlKey) return
    const by = e.deltaX > 0 ? 1 : -1
    // A swipe that began as a scroll belongs to the browser already, which then says so.
    run ||= {at: e.timeStamp, way: 0, by, tab: e.cancelable && beside(tabsAt(e.target), by)}
    if (!run.tab) return
    e.preventDefault()
    run.way += e.deltaX * run.by
    if (run.turned || run.way < TRACKPAD) return
    run.turned = true
    run.tab.click()
  }
  // A listener that can take an event makes the scroll under it wait for the answer. So only the
  // panel has it, and nothing else of the page.
  const held = new WeakSet()
  const hold = () => {
    for (const panel of document.querySelectorAll(PANEL)) {
      if (held.has(panel)) continue
      held.add(panel)
      panel.addEventListener("wheel", wheel, {passive: false, signal: gone.signal})
    }
  }
  const sheets = new MutationObserver(hold)
  sheets.observe(document.getElementById("page-overlays"), {childList: true, subtree: true})
  hold()

  return () => { gone.abort(); sheets.disconnect(); slide.drop() }
}
