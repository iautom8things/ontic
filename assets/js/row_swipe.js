// iOS Mail-style touch swipe actions on phone thread rows (/threads) and local
// worker rows (/workers). Strictly touch and phone-only: desktop #rail rows,
// mouse drags, and trackpad wheel gestures never trigger row swipes.
// Leaves the left 24 px edge alone so Mobile Safari's system edge-swipe-back
// always works, injects zero DOM nodes at rest, keeps at most one row open,
// preserves active and open trays across LiveView morphdom patches, and
// supports full-swipe commit with Undo toasts.

import {pushAside} from "./push_aside.js"

const LEFT_EDGE_PX = 24
const LOCK_PX = 10
const BTN_WIDTH = 76
const FLICK_VX = 0.35
const PANEL_OWN = "#thread-workbench, .o-inspector, .o-slide"

const phone = () => matchMedia("(width < 47.5625rem)").matches
const zoomed = () => (window.visualViewport?.scale ?? 1) > 1.01
const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches

// Labels, tone classes (all registered Ontic.Look.Pairs), and inline SVG glyphs
// matching Ontic.Icons so the dynamic tray carries zero unstyled controls or hardcoded colors.
const PIN_PATH = "M6.5 2a.75.75 0 0 0 0 1.5h.45l-.6 5.1C4.9 9.4 4 10.75 4 12.25c0 .41.34.75.75.75h4.5v4.5a.75.75 0 0 0 1.5 0V13h4.5c.41 0 .75-.34.75-.75 0-1.5-.9-2.85-2.35-3.65l-.6-5.1h.45a.75.75 0 0 0 0-1.5h-7Z"

const ACTIONS = {
  pin: {label: "Pin", tone: "o-swipe-primary", viewBox: "0 0 20 20", fill: true, icon: PIN_PATH},
  unpin: {label: "Unpin", tone: "o-swipe-primary", viewBox: "0 0 20 20", fill: true, icon: PIN_PATH, slash: "M3 3.5 17 17.5"},
  snooze: {label: "Snooze", tone: "o-swipe-quiet", icon: "M14.857 17.082a23.848 23.848 0 0 0 5.454-1.31A8.967 8.967 0 0 1 18 9.75V9A6 6 0 0 0 6 9v.75a8.967 8.967 0 0 1-2.312 6.022c1.733.64 3.56 1.085 5.455 1.31m5.714 0a24.255 24.255 0 0 1-5.714 0m5.714 0a3 3 0 1 1-5.714 0M10.5 8.25h3l-3 4.5h3"},
  archive: {label: "Archive", tone: "o-swipe-danger", icon: "M20.25 7.5l-.625 10.632a2.25 2.25 0 0 1-2.247 2.118H6.622a2.25 2.25 0 0 1-2.247-2.118L3.75 7.5m8.25 3v6.75m0 0-3-3m3 3 3-3M3.375 7.5h17.25c.621 0 1.125-.504 1.125-1.125v-1.5c0-.621-.504-1.125-1.125-1.125H3.375c-.621 0-1.125.504-1.125 1.125v1.5c0 .621.504 1.125 1.125 1.125Z"},
  dismiss: {label: "Dismiss", tone: "o-swipe-danger", icon: "M6 18 18 6M6 6l12 12"},
  wake: {label: "Wake", tone: "o-swipe-primary", icon: "M14.857 17.082a23.848 23.848 0 0 0 5.454-1.31A8.967 8.967 0 0 1 18 9.75V9A6 6 0 0 0 6 9v.75a8.967 8.967 0 0 1-2.312 6.022c1.733.64 3.56 1.085 5.455 1.31m5.714 0a24.255 24.255 0 0 1-5.714 0m5.714 0a3 3 0 1 1-5.714 0M3.124 7.5A8.969 8.969 0 0 1 5.292 3m13.416 0a8.969 8.969 0 0 1 2.168 4.5"},
  unsettle: {label: "Bring back", tone: "o-swipe-primary", icon: "M9 15 3 9m0 0 6-6M3 9h12a6 6 0 0 1 0 12h-3"},
}

let activeSwipe = false
let openState = null

export const isRowSwiping = () => activeSwipe

// Preserves an active or open swipe tray across LiveView morphdom updates on
// the same row, as long as the server's patched row still offers the same
// actions on the revealed side. Called from liveSocket's dom.onBeforeElUpdated.
export function preserveRowSwipe(from, to) {
  if (!(from instanceof Element) || !(to instanceof Element)) return
  if (!from.hasAttribute("data-swiping")) return
  const dom = from.getAttribute("data-swipe-row")
  if (!dom || to.getAttribute("data-swipe-row") !== dom) return
  const tray = from.querySelector(":scope > [data-swipe-tray]")
  if (!tray) return
  const side = tray.dataset.side
  const attr = side === "right" ? "data-swipe-right" : side === "left" ? "data-swipe-left" : null
  if (!attr) return
  if ((from.getAttribute(attr) || "") !== (to.getAttribute(attr) || "")) return
  for (const flag of ["data-swiping", "data-swipe-settle"]) {
    if (from.hasAttribute(flag)) to.setAttribute(flag, from.getAttribute(flag))
  }
  const x = from.style.getPropertyValue("--swipe-x")
  if (x) to.style.setProperty("--swipe-x", x)
  if (!to.querySelector(":scope > [data-swipe-tray]")) {
    to.prepend(tray.cloneNode(true))
  }
}

const parseActions = raw => (raw || "").split(" ").filter(name => name && ACTIONS[name])

const fullActionFor = (side, actions) => {
  if (!actions.length) return null
  if (side === "right") return actions[0]
  const last = actions.at(-1)
  return ["archive", "snooze"].includes(last) ? last : null
}

const buildTray = (row, side, actions) => {
  const tray = document.createElement("div")
  const dom = row.dataset.swipeRow
  if (dom) tray.id = `swipe-tray-${dom}`
  tray.className = "o-swipe-tray"
  tray.dataset.swipeTray = ""
  tray.dataset.side = side
  const primary = fullActionFor(side, actions)
  for (const act of actions) {
    const spec = ACTIONS[act]
    const btn = document.createElement("button")
    btn.type = "button"
    btn.className = `o-swipe-btn ${spec.tone}`
    btn.dataset.swipeAction = act
    if (act === primary) btn.dataset.swipePrimary = ""
    btn.setAttribute("aria-label", spec.label)
    const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg")
    svg.setAttribute("viewBox", spec.viewBox || "0 0 24 24")
    svg.setAttribute("aria-hidden", "true")
    svg.classList.add("size-4.5", "shrink-0")
    const path = document.createElementNS("http://www.w3.org/2000/svg", "path")
    path.setAttribute("d", spec.icon)
    if (spec.fill) {
      svg.setAttribute("fill", "currentColor")
    } else {
      svg.setAttribute("fill", "none")
      svg.setAttribute("stroke", "currentColor")
      svg.setAttribute("stroke-width", "1.8")
      path.setAttribute("stroke-linecap", "round")
      path.setAttribute("stroke-linejoin", "round")
    }
    svg.append(path)
    if (spec.slash) {
      const slash = document.createElementNS("http://www.w3.org/2000/svg", "path")
      slash.setAttribute("fill", "none")
      slash.setAttribute("stroke", "currentColor")
      slash.setAttribute("stroke-width", "1.7")
      slash.setAttribute("stroke-linecap", "round")
      slash.setAttribute("d", spec.slash)
      svg.append(slash)
    }
    const span = document.createElement("span")
    span.textContent = spec.label
    btn.append(svg, span)
    tray.append(btn)
  }
  return tray
}

const runAction = (row, action) => {
  const list = row.closest("[data-swipe-list]")
  const kind = list?.dataset.swipeList
  if (kind === "workers") {
    const ticket = row.dataset.swipeTicket
    if (!ticket || row.dataset.swipeInstance) return
    pushAside("dismiss", {ticket}, list)
    return
  }

  const dom = row.dataset.swipeRow
  if (!dom) return
  if (action === "snooze") {
    const menus = row.closest("[data-row-menus]") || list
    const r = row.getBoundingClientRect()
    pushAside("ctx_open", {
      row: dom,
      page: "snooze",
      x: Math.round(r.left + 16),
      y: Math.round(r.bottom),
      up: Math.round(r.top),
    }, menus)
    return
  }
  const payload = action === "archive"
    ? {row: dom, do: "archive", immediate: true}
    : {row: dom, do: action}
  pushAside("ctx_row", payload, list)
}

export function initRowSwipe() {
  const ac = new AbortController()
  const sig = ac.signal
  let drag = null
  let suppressClickUntil = 0

  const pruneOpen = () => {
    if (openState && (!openState.row.isConnected || !openState.tray?.isConnected)) openState = null
  }

  const cleanup = state => {
    if (!state) return
    const {row, tray} = state
    tray?.remove()
    if (openState === state) openState = null
    const ownedByOther =
      (openState && openState.row === row) ||
      (drag && drag !== state && drag.row === row)
    if (row.isConnected && !ownedByOther) {
      row.removeAttribute("data-swiping")
      row.removeAttribute("data-swipe-settle")
      row.style.removeProperty("--swipe-x")
    }
  }

  const closeState = (state, animate = true) => {
    if (!state) return
    if (openState === state) openState = null
    if (!state.row.isConnected || !animate || reducedMotion()) {
      cleanup(state)
      return
    }
    state.row.setAttribute("data-swipe-settle", "")
    state.row.style.setProperty("--swipe-x", "0px")
    setTimeout(() => {
      if (openState !== state) cleanup(state)
    }, 220)
  }

  const closeOpen = (animate = true) => {
    const state = openState
    if (!state) return
    closeState(state, animate)
  }

  const snapOpen = state => {
    const dir = state.side === "right" ? 1 : -1
    const snap = dir * state.trayWidth
    state.offset = snap
    state.full = false
    state.row.setAttribute("data-swiping", "")
    state.row.setAttribute("data-swipe-settle", "")
    if (state.tray) {
      delete state.tray.dataset.full
      state.tray.style.setProperty("--swipe-reveal", state.trayWidth + "px")
    }
    state.row.style.setProperty("--swipe-x", snap + "px")
    openState = state
  }

  const ensureTray = (state, side) => {
    const actions = side === "right" ? state.right : state.left
    if (!actions.length) {
      state.tray?.remove()
      state.tray = null
      state.side = null
      state.trayWidth = 0
      return false
    }
    if (state.side === side && state.tray) return true
    state.tray?.remove()
    state.side = side
    state.actions = actions
    state.trayWidth = actions.length * BTN_WIDTH
    state.tray = buildTray(state.row, side, actions)
    state.row.prepend(state.tray)
    return true
  }

  const commit = (state, action, fromDrag = false) => {
    const {row, side} = state
    const width = row.getBoundingClientRect().width || innerWidth
    if (openState === state) openState = null
    if (fromDrag) suppressClickUntil = performance.now() + 400
    const leaves = action === "archive" || action === "dismiss"
    if (reducedMotion()) {
      cleanup(state)
    } else if (leaves) {
      row.setAttribute("data-swipe-settle", "")
      row.style.setProperty("--swipe-x", (side === "left" ? -width : width) + "px")
      setTimeout(() => cleanup(state), 220)
    } else {
      row.setAttribute("data-swipe-settle", "")
      row.style.setProperty("--swipe-x", "0px")
      setTimeout(() => cleanup(state), 220)
    }
    runAction(row, action)
  }

  const applyDragOffset = (state, rawDx, timeStamp, clientX) => {
    const total = state.baseOffset + rawDx
    const side = total > 0 ? "right" : total < 0 ? "left" : state.side
    let visual = total

    if (!side || !ensureTray(state, side)) {
      visual = total * 0.18
    } else {
      const abs = Math.abs(total)
      const fullAct = fullActionFor(side, state.actions)
      const fullThreshold = Math.min(state.width * 0.72, Math.max(state.width * 0.52, state.trayWidth + 48))
      const wasFull = state.full
      state.full = Boolean(fullAct && abs >= fullThreshold)
      if (state.tray) {
        state.tray.style.setProperty("--swipe-reveal", Math.round(abs) + "px")
        if (state.full) state.tray.dataset.full = "true"
        else delete state.tray.dataset.full
      }
      if (state.full && !wasFull) navigator.vibrate?.(10)
      if (!fullAct && abs > state.trayWidth) {
        visual = Math.sign(total) * (state.trayWidth + (abs - state.trayWidth) * 0.25)
      }
    }

    state.offset = visual
    state.samples = [...state.samples.filter(s => timeStamp - s.at <= 100), {x: clientX, at: timeStamp}]
    state.row.style.setProperty("--swipe-x", Math.round(visual) + "px")
  }

  const finishDragState = (d, completed, target) => {
    if (!d.locked) {
      // A plain tap on an already-revealed row closes it instead of navigating.
      if (completed && openState && openState.row === d.row && !target?.closest?.("[data-swipe-tray]")) {
        closeOpen(true)
        suppressClickUntil = performance.now() + 350
      }
      return
    }

    // Never commit an action if a LiveView patch removed the row, stripped
    // data-swiping, or detached the visible tray before release.
    const trayLive = Boolean(d.row.isConnected && d.tray?.isConnected && d.row.hasAttribute("data-swiping"))
    if (d.side && !trayLive) {
      cleanup(d)
      return
    }

    suppressClickUntil = performance.now() + 400
    const first = d.samples[0]
    const last = d.samples.at(-1)
    const vx = first && last && Math.abs(last.x - first.x) >= 10
      ? (last.x - first.x) / Math.max(1, last.at - first.at)
      : 0

    if (completed && d.full && d.side) {
      const act = fullActionFor(d.side, d.actions)
      if (act) return commit(d, act, true)
    }

    const dir = d.side === "right" ? 1 : d.side === "left" ? -1 : 0
    const abs = Math.abs(d.offset)
    const flickOpen = dir !== 0 && vx * dir > FLICK_VX && abs >= 24
    const flickClose = dir !== 0 && vx * dir < -FLICK_VX
    const shouldOpen = completed && dir !== 0 && d.tray && !flickClose && (flickOpen || abs >= Math.min(56, d.trayWidth * 0.45))

    if (shouldOpen) {
      snapOpen(d)
    } else {
      closeState(d, true)
    }
  }

  // Tap on a revealed tray button executes its action.
  document.addEventListener("click", e => {
    pruneOpen()
    const btn = e.target instanceof Element ? e.target.closest("[data-swipe-action]") : null
    if (btn && openState?.tray?.contains(btn)) {
      e.preventDefault()
      e.stopPropagation()
      const state = openState
      commit(state, btn.dataset.swipeAction, false)
      return
    }
    if (performance.now() < suppressClickUntil) {
      if (e.target instanceof Element && e.target.closest("#toasts, [role=menu], .o-sheet, .o-slide")) return
      e.preventDefault()
      e.stopPropagation()
    }
  }, {capture: true, signal: sig})

  // Touch swipe on phones; left 24 px edge stays clear for Safari system swipe-back.
  document.addEventListener("touchstart", e => {
    pruneOpen()
    if (!phone() || zoomed()) return
    const target = e.target instanceof Element ? e.target : null
    if (target?.closest(PANEL_OWN)) return
    if (e.touches.length !== 1) {
      if (drag) {
        activeSwipe = false
        closeOpen(true)
        cleanup(drag)
        drag = null
      }
      return
    }

    const t = e.touches[0]
    if (openState) {
      if (openState.tray?.contains(e.target)) return
      if (!openState.row.contains(e.target)) {
        closeOpen(true)
        suppressClickUntil = performance.now() + 350
        return
      }
    }

    // Reserve the left 24 px edge for Safari's system swipe-back gesture.
    if (t.clientX < LEFT_EDGE_PX) return

    const row = target ? target.closest("[data-swipe-row]") : null
    if (!row || !row.closest("[data-swipe-list]")) return
    if (row.closest("[data-selecting='true']")) return
    if (e.target.closest("input, textarea, select, [contenteditable]")) return

    const right = parseActions(row.dataset.swipeRight)
    const left = parseActions(row.dataset.swipeLeft)
    if (!right.length && !left.length) return

    const continuing = openState?.row === row ? openState : null
    const baseOffset = continuing ? continuing.offset : 0
    if (openState && openState !== continuing) closeOpen(true)

    drag = {
      row,
      right,
      left,
      startX: t.clientX,
      startY: t.clientY,
      baseOffset,
      offset: baseOffset,
      locked: false,
      width: row.getBoundingClientRect().width || innerWidth,
      tray: continuing?.tray || null,
      side: continuing?.side || null,
      actions: continuing?.actions || [],
      trayWidth: continuing?.trayWidth || 0,
      full: false,
      samples: [{x: t.clientX, at: e.timeStamp}],
    }
  }, {passive: true, signal: sig})

  document.addEventListener("touchmove", e => {
    if (!drag) return
    if (e.touches.length !== 1) {
      activeSwipe = false
      const d = drag
      drag = null
      cleanup(d)
      return
    }
    const t = e.touches[0]
    const rawDx = t.clientX - drag.startX
    const rawDy = t.clientY - drag.startY

    if (!drag.locked) {
      if (Math.hypot(rawDx, rawDy) < LOCK_PX) return
      if (Math.abs(rawDy) > Math.abs(rawDx) * 0.75) {
        drag = null
        return
      }
      drag.locked = true
      activeSwipe = true
      drag.row.removeAttribute("data-swipe-settle")
      drag.row.setAttribute("data-swiping", "")
    }

    if (e.cancelable) e.preventDefault()
    applyDragOffset(drag, rawDx, e.timeStamp, t.clientX)
  }, {passive: false, signal: sig})

  const endTouchDrag = e => {
    if (!drag) return
    const d = drag
    drag = null
    activeSwipe = false
    finishDragState(d, e.type === "touchend", e.target)
  }

  document.addEventListener("touchend", endTouchDrag, {passive: true, signal: sig})
  document.addEventListener("touchcancel", endTouchDrag, {passive: true, signal: sig})

  const reconcileState = state => {
    if (!state) return false
    const row = state.row
    if (!row.isConnected || !row.dataset.swipeRow || row.closest("[data-selecting='true']")) {
      cleanup(state)
      return false
    }
    state.right = parseActions(row.dataset.swipeRight)
    state.left = parseActions(row.dataset.swipeLeft)
    if (state.side) {
      const liveTray = row.querySelector(":scope > [data-swipe-tray]")
      const allowed = state.side === "right" ? state.right : state.left
      const sameActions =
        allowed.length === state.actions.length &&
        allowed.every((act, i) => act === state.actions[i])
      if (!liveTray || !row.hasAttribute("data-swiping") || !sameActions) {
        cleanup(state)
        return false
      }
      state.tray = liveTray
    }
    return true
  }

  // Reconcile active/open swipe state right after every LiveView DOM patch.
  // Aborts cleanly without firing actions if the row disappeared, entered
  // Select mode, or lost its tray.
  document.addEventListener("phx:update", () => {
    if (openState && !reconcileState(openState)) openState = null
    if (drag && !reconcileState(drag)) {
      drag = null
      activeSwipe = false
    }
  }, {signal: sig})

  const cancelAll = () => {
    if (drag) {
      const d = drag
      drag = null
      activeSwipe = false
      cleanup(d)
    }
    closeOpen(false)
  }

  // Escape, scrolling, visibility loss, breakpoint changes, or navigating closes any active/open swipe.
  document.addEventListener("keydown", e => {
    if (e.key === "Escape" && openState) {
      e.preventDefault()
      closeOpen(true)
    }
  }, {signal: sig})
  document.addEventListener("scroll", () => { if (openState && !drag) closeOpen(true) }, {capture: true, passive: true, signal: sig})
  window.addEventListener("phx:navigate", cancelAll, {signal: sig})
  window.addEventListener("pagehide", cancelAll, {signal: sig})
  document.addEventListener("visibilitychange", () => { if (document.hidden) cancelAll() }, {signal: sig})
  const mq = matchMedia("(width < 47.5625rem)")
  mq.addEventListener("change", () => { if (!mq.matches) cancelAll() }, {signal: sig})

  return () => {
    ac.abort()
    cancelAll()
  }
}
