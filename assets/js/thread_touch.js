// Touch-first thread interactions on phones:
// 1. Tap the thread conversation body (outside links, buttons, and interactive
//    controls) or drag down into the composer dock to dismiss the on-screen
//    software keyboard at once.
// 2. Swipe left from the right side (within 64 px of the right viewport edge,
//    extending past Mobile Safari's right-edge forward zone) of a thread to
//    open the Workbench panel sheet with a live edge pull indicator.

const RIGHT_EDGE_PX = 64
const EDGE_COMMIT_PX = 48
const EDGE_FLICK_VX = -0.35
const CUE_IDLE_MS = 1000

const FIELD = "input, textarea, select, [contenteditable]"
const PANEL_OWN = "#thread-workbench, .o-inspector, .o-slide"
const INTERACTIVE = "a[href], button, input, textarea, select, [contenteditable], summary, label, [role=button], [role=tab], [role=menuitem], [role=switch], [role=option], [data-row-menu], [data-marker], [data-swipe-tray]"

const phone = () => matchMedia("(width < 47.5625rem)").matches
const zoomed = () => (window.visualViewport?.scale ?? 1) > 1.01
const visible = el => !!el && (el.checkVisibility ? el.checkVisibility({checkVisibilityCSS: true}) : el.getClientRects().length > 0)
const overlayOpen = () => Boolean(
  "picking" in document.documentElement.dataset ||
  document.getElementById("annotator") ||
  document.querySelector(".o-slide:not([hidden]), #thread-workbench[data-state=open], .o-inspector[data-state=open], .o-sheet[data-state=open]:not([data-under]), [data-kind=menu][data-x][data-state=open]")
)

const sideways = el => {
  for (let node = el; node && node !== document.body; node = node.parentElement) {
    if (node.scrollWidth > node.clientWidth + 1 && /(auto|scroll)/.test(getComputedStyle(node).overflowX)) {
      return true
    }
  }
  return false
}

const hasSelection = () => {
  const s = window.getSelection?.()
  return Boolean(s && !s.isCollapsed && s.toString().trim() !== "")
}

export function initThreadTouch() {
  const ac = new AbortController()
  const sig = ac.signal

  let suppressClickUntil = 0
  let kbTouch = null
  let edge = null
  let cue = null
  let cueTimer = null

  const removeCue = () => {
    if (cueTimer) {
      clearTimeout(cueTimer)
      cueTimer = null
    }
    cue?.remove()
    cue = null
  }

  const cancelAll = () => {
    kbTouch = null
    edge = null
    removeCue()
  }

  const showCue = pullPx => {
    if (!cue) {
      cue = document.createElement("div")
      cue.className = "o-edge-cue"
      cue.setAttribute("aria-hidden", "true")
      const bar = document.createElement("span")
      bar.className = "o-edge-cue-bar"
      cue.append(bar)
      document.body.append(cue)
    }
    const clamped = Math.min(44, Math.max(0, pullPx * 0.45))
    cue.style.transform = `translate3d(${-Math.round(clamped)}px, -50%, 0)`
    cue.dataset.ready = pullPx >= EDGE_COMMIT_PX ? "true" : "false"
    if (cueTimer) clearTimeout(cueTimer)
    // Never let a floating pull indicator linger past 1 second if Safari steals
    // the gesture without firing touchcancel.
    cueTimer = setTimeout(() => {
      cueTimer = null
      edge = null
      removeCue()
    }, CUE_IDLE_MS)
  }

  const composerFocused = () => {
    const active = document.activeElement
    return Boolean(active instanceof HTMLElement && active.closest("#composer-dock") && active.matches(FIELD))
  }

  const dismissKeyboard = () => {
    const active = document.activeElement
    if (active instanceof HTMLElement && active.closest("#composer-dock") && active.matches(FIELD)) {
      active.blur()
      return true
    }
    return false
  }

  // Swallow stray synthetic click on the edge after a right-edge swipe commits,
  // while never blocking taps on toasts, menus, or sheets.
  document.addEventListener("click", e => {
    if (performance.now() >= suppressClickUntil) return
    if (e.target instanceof Element && e.target.closest("#toasts, [role=menu], .o-sheet, .o-slide")) return
    e.preventDefault()
    e.stopImmediatePropagation()
  }, {capture: true, signal: sig})

  document.addEventListener("touchstart", e => {
    if (e.touches.length !== 1) {
      kbTouch = null
      if (edge) { removeCue(); edge = null }
      return
    }

    const target = e.target instanceof Element ? e.target : null
    if (!target) return
    if (target.closest(PANEL_OWN)) {
      kbTouch = null
      if (edge) { removeCue(); edge = null }
      return
    }
    const t = e.touches[0]

    // 1. Keyboard dismiss tracking inside the thread conversation or composer dock
    const thread = document.getElementById("thread")
    // A tap beside an open sheet or menu closes that, and they write on.
    if (composerFocused() && thread && !overlayOpen()) {
      const dock = document.getElementById("composer-dock")
      const inSheet = Boolean(target.closest(".o-sheet, [role=menu], [data-snap-ui]"))
      const inDock = Boolean(dock?.contains(target))
      const inConversation = Boolean(thread.contains(target) && !target.closest("#thread-header"))
      if (dock && !inSheet && (inDock || inConversation)) {
        const inInteractive = Boolean(target.closest(INTERACTIVE))
        const textarea = target.closest("textarea")
        const canDragDock = inDock && (!textarea || textarea.scrollTop <= 1)
        kbTouch = {
          x: t.clientX,
          y: t.clientY,
          at: e.timeStamp,
          inDock,
          inInteractive,
          canDragDock,
          dockTop: dock.getBoundingClientRect().top,
          moved: false,
          dismissed: false,
        }
      } else {
        kbTouch = null
      }
    } else {
      kbTouch = null
    }

    // 2. Right-edge swipe left in thread -> open Workbench sheet
    const toggle = phone() ? document.getElementById("workbench-toggle") : null
    if (
      toggle &&
      visible(toggle) &&
      toggle.getAttribute("aria-expanded") !== "true" &&
      !overlayOpen() &&
      !zoomed() &&
      t.clientX >= innerWidth - RIGHT_EDGE_PX &&
      !target.closest("#thread-header, input, textarea, select, [contenteditable], canvas, iframe, [role=slider]") &&
      !sideways(target)
    ) {
      edge = {
        x: t.clientX,
        y: t.clientY,
        locked: false,
        dx: 0,
        toggle,
        samples: [{x: t.clientX, at: e.timeStamp}],
      }
    } else {
      edge = null
    }
  }, {passive: true, signal: sig})

  document.addEventListener("touchmove", e => {
    if (e.touches.length !== 1) return
    const t = e.touches[0]

    // Keyboard dismiss on downward drag into composer (or downward drag on dock)
    if (kbTouch && !kbTouch.dismissed) {
      const dx = t.clientX - kbTouch.x
      const dy = t.clientY - kbTouch.y
      if (Math.hypot(dx, dy) > 10) kbTouch.moved = true
      const downward = dy > 14 && dy > Math.abs(dx) * 1.1
      if (downward) {
        if (!kbTouch.inDock && t.clientY >= kbTouch.dockTop - 8) {
          kbTouch.dismissed = dismissKeyboard()
        } else if (kbTouch.canDragDock && dy >= 28) {
          kbTouch.dismissed = dismissKeyboard()
        }
      }
    }

    // Right-edge swipe left tracking
    if (edge) {
      const dx = t.clientX - edge.x
      const dy = t.clientY - edge.y
      if (!edge.locked) {
        if (dx < -2 && Math.abs(dx) > Math.abs(dy) * 1.25 && e.cancelable) e.preventDefault()
        if (Math.hypot(dx, dy) < 10) return
        if (dx >= 0 || Math.abs(dx) <= Math.abs(dy) * 1.25) {
          edge = null
          removeCue()
          return
        }
        edge.locked = true
      }
      if (e.cancelable) e.preventDefault()
      edge.dx = dx
      const now = e.timeStamp
      edge.samples = [...edge.samples.filter(s => now - s.at <= 100), {x: t.clientX, at: now}]
      showCue(-dx)
    }
  }, {passive: false, signal: sig})

  const endTouch = e => {
    // Complete tap-to-dismiss keyboard in thread messages area
    if (kbTouch && e.touches.length === 0) {
      const kb = kbTouch
      kbTouch = null
      if (
        e.type === "touchend" &&
        !kb.dismissed &&
        !kb.moved &&
        !kb.inDock &&
        !kb.inInteractive &&
        e.timeStamp - kb.at <= 350 &&
        !hasSelection()
      ) {
        dismissKeyboard()
      }
    }

    // Complete right-edge swipe left -> open Workbench
    if (edge && e.touches.length === 0) {
      const state = edge
      edge = null
      removeCue()
      if (e.type === "touchend" && state.locked) {
        const first = state.samples[0]
        const last = state.samples.at(-1)
        const vx = first && last && Math.abs(last.x - first.x) >= 10
          ? (last.x - first.x) / Math.max(1, last.at - first.at)
          : 0
        if (state.dx <= -EDGE_COMMIT_PX || (vx <= EDGE_FLICK_VX && state.dx <= -24)) {
          state.toggle.click()
          suppressClickUntil = performance.now() + 350
        }
      }
    }
  }

  document.addEventListener("touchend", endTouch, {passive: true, signal: sig})
  document.addEventListener("touchcancel", endTouch, {passive: true, signal: sig})
  window.addEventListener("phx:navigate", cancelAll, {signal: sig})
  window.addEventListener("pagehide", cancelAll, {signal: sig})
  window.addEventListener("blur", cancelAll, {signal: sig})
  document.addEventListener("visibilitychange", () => { if (document.hidden) cancelAll() }, {signal: sig})

  return () => {
    ac.abort()
    cancelAll()
  }
}
