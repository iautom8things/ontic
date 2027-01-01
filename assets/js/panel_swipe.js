// A swipe with a finger, pointer drag on non-text chrome, or on a trackpad turns to the next tab
// of the panel beside a thread (ontic.web.threads.req.panel_swipe). It presses that tab, so it
// does what a tap on it does. Under a finger the two tabs move with it (panel_slide.js).

import {panelSlide} from "@/js/panel_slide.js"
import {hitText, swallowNextClick} from "@/js/image_gallery.js"

// What moves sideways itself, or is drawn and written on, keeps its own touches. A diff scrolls its
// lines, and a widget's frame never tells the page of a touch in it.
const OWN = "input, textarea, select, [contenteditable=true], canvas, iframe, .o-chart, [role=slider], [role=separator], #diff-sheet, .o-terminal, .o-terminal-keys"
const TEXT_BLOCK = "pre, code, .md-prose, [data-exact-words], [data-agent-words]"
const PANEL = "#thread-workbench, .o-inspector"
const BAR = ".o-panel-bar"
// The browser goes back with a swipe from the edge of the screen.
const EDGE = 32
const FINGER = 56, POINTER = 72, TRACKPAD = 90
// After this much way a finger or pointer has shown where it goes. It goes sideways when that is
// clearly more than up or down, and else it scrolls. This far in its last moments it flicks.
const SLOP = 10, SIDEWAYS = 1.5, FLICK = 20, FLICK_MS = 100
// The wheel runs on after the fingers left. Its next turn starts once it was still.
const STILL_MS = 300

const seen = el => !!el?.checkVisibility?.({visibilityProperty: true})

const sideways = (el, panel) => {
  for (; el && el !== panel; el = el.parentElement)
    if (el.scrollWidth > el.clientWidth + 1 && /auto|scroll/.test(getComputedStyle(el).overflowX)) return true
  return false
}

const panelAt = target => {
  if (!(target instanceof Element)) return null
  const direct = target.closest(PANEL)
  if (direct) return direct
  if (!target.closest(BAR)) return null
  const first = document.querySelector("#thread-workbench:not([data-under])")
  if (first && first.dataset.state === "open" && !first.inert && seen(first)) return first
  return [...document.querySelectorAll(".o-inspector")].find(
    el => el.dataset.state === "open" && !el.inert && !el.hasAttribute("data-under") && seen(el)
  ) || null
}

// The tabs that a swipe over `target` turns through, or none.
const tabsAt = target => {
  const panel = panelAt(target)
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

const settleBody = (el, reduced) => {
  if (!el) return
  if (reduced) {
    el.style.removeProperty("transition")
    el.style.removeProperty("transform")
    return
  }
  let done = false
  const clear = () => {
    if (done) return
    done = true
    el.removeEventListener("transitionend", clear)
    clearTimeout(timer)
    el.style.removeProperty("transition")
    el.style.removeProperty("transform")
  }
  el.style.transition = "transform var(--o-dur-enter) var(--o-ease-out)"
  el.style.transform = "translate3d(0, 0, 0)"
  el.addEventListener("transitionend", clear, {once: true})
  const timer = setTimeout(clear, 260)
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
      // It zooms, or moves the end of a selection.
      if (e.touches.length > 1 || !getSelection().isCollapsed) return touch = null
      if (Math.hypot(x, y) < SLOP) return
      if (Math.abs(x) < SIDEWAYS * Math.abs(y)) return touch = null
      if (still() && Math.abs(x) < FINGER) return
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

  // Desktop mouse/pointer drag over non-text panel space or tab bar switches tabs without
  // breaking text selection inside prose, cards, or logs.
  let drag = null
  const unbindDrag = () => {
    window.removeEventListener("pointermove", onDragMove)
    window.removeEventListener("pointerup", onDragUp)
    window.removeEventListener("pointercancel", onDragCancel)
    window.removeEventListener("blur", onDragCancel)
  }
  const finishDrag = commit => {
    if (!drag) return
    const d = drag
    drag = null
    unbindDrag()
    delete d.panel.dataset.panelDragging
    if (!d.active) return
    swallowNextClick()
    const last = d.path.at(-1)
    const way = Math.abs(last.x - d.x - d.fromX)
    const late = (d.path[0].x - last.x) * d.by
    const turns = commit && d.next && way >= FINGER && (late > FLICK || (late >= 0 && way >= POINTER))
    if (turns) {
      d.body?.style.removeProperty("transition")
      d.body?.style.removeProperty("transform")
      d.next.click()
    } else {
      settleBody(d.body, still())
    }
  }
  const onDragMove = e => {
    if (!drag || e.pointerId !== drag.id) return
    const dx = e.clientX - drag.x, dy = e.clientY - drag.y
    if (!drag.active) {
      if (!getSelection().isCollapsed) {
        drag = null
        unbindDrag()
        return
      }
      if (Math.hypot(dx, dy) < SLOP) return
      if (Math.abs(dy) > Math.max(16, Math.abs(dx) / 2)) {
        drag = null
        unbindDrag()
        return
      }
      drag.active = true
      drag.fromX = dx
      drag.by = dx < 0 ? 1 : -1
      drag.next = beside(drag.tabs, drag.by)
      drag.panel.dataset.panelDragging = "true"
      drag.body = drag.panel.querySelector(".overflow-y-auto, [data-panel-body]") || drag.panel
      getSelection()?.removeAllRanges()
    }
    e.preventDefault()
    drag.path = [...drag.path.filter(p => e.timeStamp - p.at < FLICK_MS), {x: e.clientX, at: e.timeStamp}]
    if (!still() && drag.body) {
      const delta = dx - drag.fromX
      const tx = drag.next
        ? Math.max(-96, Math.min(96, delta * 0.45))
        : Math.max(-24, Math.min(24, delta * 0.2))
      drag.body.style.transition = "none"
      drag.body.style.transform = `translate3d(${Math.round(tx)}px, 0, 0)`
    }
  }
  const onDragUp = e => { if (drag && e.pointerId === drag.id) finishDrag(true) }
  const onDragCancel = e => { if (drag && (!e?.pointerId || e.pointerId === drag.id)) finishDrag(false) }

  document.addEventListener("pointerdown", e => {
    if (e.pointerType !== "mouse" || e.button !== 0 || !e.isPrimary) return
    if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return
    const target = e.target instanceof Element ? e.target : null
    if (!target) return
    const panel = panelAt(target)
    if (!panel) return
    const tabs = tabsAt(target)
    if (tabs.length < 2) return
    const onBar = !!target.closest(BAR + ", [data-panel-head]")
    if (!onBar && (target.closest(TEXT_BLOCK) || hitText(target, e.clientX, e.clientY))) return
    drag = {
      id: e.pointerId,
      panel,
      tabs,
      x: e.clientX,
      y: e.clientY,
      active: false,
      fromX: 0,
      by: 0,
      next: null,
      body: null,
      path: [{x: e.clientX, at: e.timeStamp}]
    }
    window.addEventListener("pointermove", onDragMove)
    window.addEventListener("pointerup", onDragUp)
    window.addEventListener("pointercancel", onDragCancel)
    window.addEventListener("blur", onDragCancel)
  }, {signal: gone.signal})

  // Two fingers sideways are also the browser's Back and Forward. Where a tab lies that way the
  // panel takes the whole swipe, from its first event until the wheel is still. Where none does the
  // browser keeps it.
  let run = null
  const wheel = e => {
    if (run && e.timeStamp - run.at > STILL_MS) run = null
    if (run) run.at = e.timeStamp
    const mult = e.deltaMode === 1 ? 16 : 1
    const dx = e.deltaX * mult, dy = e.deltaY * mult
    if (Math.abs(dx) <= Math.abs(dy) || e.shiftKey || e.ctrlKey) return
    const by = dx > 0 ? 1 : -1
    // A swipe that began as a scroll belongs to the browser already, which then says so.
    run ||= {at: e.timeStamp, way: 0, by, tab: e.cancelable && beside(tabsAt(e.target), by)}
    if (!run.tab) return
    e.preventDefault()
    run.way += dx * run.by
    if (run.turned || run.way < TRACKPAD) return
    run.turned = true
    run.tab.click()
  }
  // A listener that can take an event makes the scroll under it wait for the answer. So only the
  // panel has it, and nothing else of the page.
  const held = new WeakSet()
  const hold = () => {
    for (const panel of document.querySelectorAll(PANEL + ", " + BAR)) {
      if (held.has(panel)) continue
      held.add(panel)
      panel.addEventListener("wheel", wheel, {passive: false, signal: gone.signal})
    }
  }
  const sheets = new MutationObserver(hold)
  sheets.observe(document.getElementById("page-overlays"), {childList: true, subtree: true})
  hold()

  return () => { finishDrag(false); gone.abort(); sheets.disconnect(); slide.drop() }
}
