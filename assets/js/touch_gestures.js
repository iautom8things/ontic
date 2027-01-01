// Touch-first context menus and global Annotate for Ontic on Mobile Safari and
// home-screen PWA:
// 1. Global two-finger tap anywhere -> opens the page context menu bottom sheet
//    with Annotate page and Comment on a part (zero conflict with scrolling,
//    links, text selection, or pinch zoom).
// 2. Global ~450 ms single-finger long-press on any context-menu target, row,
//    card, header, thread message, or non-prose/non-input chrome (including
//    inside open sheets) -> dispatches contextmenu so RowMenu, SelectionQuote,
//    or PageSnap opens the matching bottom action sheet with tactile feedback,
//    no Safari link preview, and no ghost click on lift.

const LEFT_EDGE_PX = 24
const LONG_PRESS_MS = 450
const LONG_PRESS_MOVE_PX = 10
const TWO_FINGER_PAIR_MS = 140
const TWO_FINGER_MAX_MS = 380
const TWO_FINGER_MOVE_PX = 14
const TWO_FINGER_SPAN_PX = 10

const TWO_FINGER_SKIP = "[role=menu], [data-gallery], #about-body, [phx-hook*='ImageZoom'], [data-zoomed='true'], canvas"
const LONG_PRESS_SKIP = "input, textarea, select, [contenteditable], canvas, iframe, [role=slider], [role=separator], [data-sheet-grab], [role=menu], [data-snap-ui], [data-swipe-tray], [data-ctx-scrim], .o-terminal, .o-terminal-keys"
const THREAD_MSG = "#entries [data-entry=you], #entries [data-entry=agent], #entries [data-entry=run]"

const touchSpan = (a, b) => Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY)

const hasSelection = () => {
  const s = window.getSelection?.()
  return Boolean(s && !s.isCollapsed && s.toString().trim() !== "")
}

const isRowSwiping = () => Boolean(document.querySelector("[data-swiping]"))

const pulseTarget = target =>
  target.closest?.(".o-triage-row, [data-row-menus] > *, [id^=worker-], a[id^=project-row-], [id^=repo-row-], a[id^=peer-project-row-], [id^=waiting-row-], [data-entry], [data-card], header") || target

export function initTouchGestures() {
  const ac = new AbortController()
  const sig = ac.signal

  let ghostClick = null
  let activeLongPressId = null

  // Global two-finger tap -> Page context menu (Annotate page + Comment on a part)
  let twoTap = null
  const cancelTwoTap = () => { twoTap = null }

  // Global 450 ms long-press -> matching context menu bottom sheet
  let longPress = null
  let clearSelectionUntil = 0

  const cancelLongPress = () => {
    if (!longPress) return
    clearTimeout(longPress.timer)
    longPress.pulse?.removeAttribute("data-longpress")
    longPress = null
  }

  // Suppress the browser's ghost synthetic click after a long-press or
  // two-finger tap. A real follow-up tap starts with a new touchstart (which
  // clears ghostClick), so immediate taps on newly opened menu items, sheets,
  // or Undo toasts always work while lifting a held finger never clicks
  // whatever item appeared underneath it.
  document.addEventListener("click", e => {
    if (!ghostClick) return
    if (performance.now() >= ghostClick.until) {
      ghostClick = null
      return
    }
    if (ghostClick.allowOverlay && e.target instanceof Element) {
      if (e.target.closest("#toasts, [role=menu]")) return
      const sheet = e.target.closest(".o-sheet")
      if (sheet && sheet !== ghostClick.sheet) return
    }
    e.preventDefault()
    e.stopImmediatePropagation()
  }, {capture: true, signal: sig})

  // If iOS Safari starts selecting a word right before or right after our
  // 450 ms message long-press fires, respect early selections and clear late
  // incidental ones created after the menu already opened.
  document.addEventListener("selectionchange", () => {
    if (longPress && hasSelection()) cancelLongPress()
    if (performance.now() < clearSelectionUntil && hasSelection()) {
      window.getSelection()?.removeAllRanges()
    }
  }, {signal: sig})

  document.addEventListener("scroll", () => {
    cancelLongPress()
    cancelTwoTap()
  }, {capture: true, passive: true, signal: sig})

  // Real Safari fires gesturechange during pinch-zoom even for tiny span changes.
  document.addEventListener("gesturechange", e => {
    if (twoTap && Math.abs((e.scale ?? 1) - 1) > 0.04) cancelTwoTap()
  }, {passive: true, signal: sig})

  // First-finger timestamp for pairing a slightly staggered two-finger tap.
  let firstFingerAt = 0

  document.addEventListener("touchstart", e => {
    const count = e.touches.length
    const target = e.target instanceof Element ? e.target : null
    if (!target) return

    // A new touch after the previous gesture lifted means the user is tapping
    // the newly opened menu, sheet, or toast: stop suppressing clicks.
    if (ghostClick?.lifted) ghostClick = null

    // Two-finger tap tracking
    if (count === 1) {
      firstFingerAt = e.timeStamp
    } else if (count === 2) {
      cancelLongPress()
      const a = e.touches[0], b = e.touches[1]
      const targetA = a.target instanceof Element ? a.target : target
      const targetB = b.target instanceof Element ? b.target : target
      const blocked =
        "picking" in document.documentElement.dataset ||
        Boolean(document.getElementById("annotator")) ||
        Boolean(targetA.closest(TWO_FINGER_SKIP) || targetB.closest(TWO_FINGER_SKIP))
      const simultaneous = (e.changedTouches?.length || 0) >= 2
      if (!blocked && (simultaneous || e.timeStamp - firstFingerAt <= TWO_FINGER_PAIR_MS)) {
        twoTap = {
          startedAt: e.timeStamp,
          startSpan: touchSpan(a, b),
          points: new Map([
            [a.identifier, {x: a.clientX, y: a.clientY}],
            [b.identifier, {x: b.clientX, y: b.clientY}],
          ]),
          midX: (a.clientX + b.clientX) / 2,
          midY: (a.clientY + b.clientY) / 2,
          target,
        }
      } else {
        cancelTwoTap()
      }
      return
    } else if (count > 2) {
      cancelTwoTap()
      cancelLongPress()
      return
    }

    const t = e.touches[0]

    // 450 ms Long-press tracking (leaving the left 24 px edge clear for Safari back swipe)
    cancelLongPress()
    if (t.clientX < LEFT_EDGE_PX) return
    if (target.closest(LONG_PRESS_SKIP)) return
    if (hasSelection()) return
    if ("picking" in document.documentElement.dataset || document.getElementById("annotator")) return

    // Prose blocks outside thread messages (such as an artifact document) keep native selection.
    const inThreadMsg = Boolean(target.closest(THREAD_MSG))
    if (!inThreadMsg && target.closest(".md-prose, pre")) return

    // A heading is text to select, and Comment goes with it, except where it is part of a row or a bar.
    if (!inThreadMsg && target.closest("h1, h2, h3") && !target.closest("a, button, [data-row-menus], #thread-header, #page-bar")) return

    // A standalone button already owns tap interaction, except rows, messages, and headers.
    const inRowMenu = Boolean(target.closest("[data-row-menus]"))
    if (!inRowMenu && !inThreadMsg && target.closest("button:not([data-row-link])")) return

    const x = t.clientX, y = t.clientY
    const id = t.identifier
    const pulse = pulseTarget(target)
    const state = {
      id,
      x,
      y,
      target,
      pulse,
      inThreadMsg,
      timer: setTimeout(() => {
        if (longPress !== state) return
        longPress = null
        if (isRowSwiping() || hasSelection() || !target.isConnected) return
        activeLongPressId = id
        ghostClick = {until: performance.now() + 4000, lifted: false, allowOverlay: false, sheet: null}
        clearSelectionUntil = performance.now() + 800
        window.getSelection()?.removeAllRanges()
        navigator.vibrate?.(12)
        pulse.setAttribute("data-longpress", "fired")
        setTimeout(() => pulse.removeAttribute("data-longpress"), 180)
        const synthetic = new MouseEvent("contextmenu", {
          bubbles: true,
          cancelable: true,
          clientX: x,
          clientY: y,
          button: 2,
        })
        target.dispatchEvent(synthetic)
      }, LONG_PRESS_MS),
    }
    longPress = state
  }, {passive: true, signal: sig})

  document.addEventListener("touchmove", e => {
    if (twoTap) {
      if (e.timeStamp - twoTap.startedAt > TWO_FINGER_MAX_MS || e.touches.length > 2) {
        cancelTwoTap()
      } else {
        if (
          e.touches.length === 2 &&
          Math.abs(touchSpan(e.touches[0], e.touches[1]) - twoTap.startSpan) > TWO_FINGER_SPAN_PX
        ) {
          cancelTwoTap()
        } else {
          for (const t of e.touches) {
            const origin = twoTap.points.get(t.identifier)
            if (!origin || Math.hypot(t.clientX - origin.x, t.clientY - origin.y) > TWO_FINGER_MOVE_PX) {
              cancelTwoTap()
              break
            }
          }
        }
      }
    }

    if (e.touches.length !== 1) return
    const t = e.touches[0]

    if (longPress) {
      if (isRowSwiping() || Math.hypot(t.clientX - longPress.x, t.clientY - longPress.y) > LONG_PRESS_MOVE_PX) {
        cancelLongPress()
      }
    }
  }, {passive: true, signal: sig})

  const endTouch = e => {
    cancelLongPress()

    // Lifting the finger that just fired long-press starts the short ghost-click window.
    if (activeLongPressId !== null) {
      const lifted = [...(e.changedTouches || [])].some(t => t.identifier === activeLongPressId) || e.touches.length === 0
      if (lifted) {
        activeLongPressId = null
        ghostClick = {until: performance.now() + 450, lifted: true, allowOverlay: false, sheet: null}
        clearSelectionUntil = performance.now() + 300
        window.getSelection()?.removeAllRanges()
        requestAnimationFrame(() => window.getSelection()?.removeAllRanges())
      }
    }

    // Complete two-finger tap once all fingers lift.
    if (twoTap) {
      const movedOnLift = [...(e.changedTouches || [])].some(t => {
        const origin = twoTap.points.get(t.identifier)
        return origin && Math.hypot(t.clientX - origin.x, t.clientY - origin.y) > TWO_FINGER_MOVE_PX
      })
      if (e.type === "touchcancel" || movedOnLift || e.timeStamp - twoTap.startedAt > TWO_FINGER_MAX_MS) {
        cancelTwoTap()
      } else if (e.touches.length === 0) {
        const tap = twoTap
        twoTap = null
        ghostClick = {
          until: performance.now() + 380,
          lifted: true,
          allowOverlay: true,
          sheet: tap.target.closest?.(".o-sheet") || null,
        }
        navigator.vibrate?.(10)
        window.dispatchEvent(new CustomEvent("ontic:page-menu", {
          detail: {x: Math.round(tap.midX), y: Math.round(tap.midY), target: tap.target},
        }))
      }
    }
  }

  document.addEventListener("touchend", endTouch, {passive: true, signal: sig})
  document.addEventListener("touchcancel", endTouch, {passive: true, signal: sig})

  return () => {
    ac.abort()
    cancelLongPress()
    cancelTwoTap()
  }
}
