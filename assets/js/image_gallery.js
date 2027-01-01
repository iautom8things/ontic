// Shared image zoom and multi-image gallery navigation for AboutSheet (decision cards)
// and thread/composer image lightboxes.
//
// Supports:
// - 2-finger pinch zoom (touch + trackpad ctrl+wheel) and double-tap 3x zoom with centered focus
// - 1-finger pan (native overflow scroll) and desktop mouse-drag pan when zoomed in
// - Touch 1-finger horizontal swipe tracking + rubber-band at ends (at 1x zoom)
// - Touch 1-finger downward swipe to close (at 1x zoom, scrollTop <= 0)
// - Desktop mouse/pointer drag left/right (at 1x zoom)
// - macOS trackpad 2-finger horizontal wheel swipe with gesture cooldown & overscroll containment
// - Keyboard ArrowLeft / ArrowRight when the viewer is the top open sheet

const EDGE = 24
const SLOP = 10
const SWIPE_PX = 56
const POINTER_PX = 72
const FLICK_PX = 20
const FLICK_MS = 100
const CLOSE_PX = 90
const CLOSE_FLICK_V = 0.5
const TRACKPAD_PX = 80
const STILL_MS = 300

const INTERACTIVE =
  "button, a, input, textarea, select, [contenteditable], iframe, canvas, .o-chart, [role=slider]"
const FIELD = "input, textarea, select, [contenteditable]"

const reducedMotion = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches

const sideways = (el, boundary) => {
  for (let node = el; node && node !== boundary; node = node.parentElement) {
    if (node.scrollWidth > node.clientWidth + 1 && /auto|scroll/.test(getComputedStyle(node).overflowX)) {
      return true
    }
  }
  return false
}

export const hitText = (target, x, y) => {
  if (!(target instanceof Element)) return false
  if (getComputedStyle(target).userSelect === "none") return false
  const walker = document.createTreeWalker(target, NodeFilter.SHOW_TEXT)
  const range = document.createRange()
  for (let node; (node = walker.nextNode()); ) {
    if (!node.nodeValue || !node.nodeValue.trim()) continue
    range.selectNodeContents(node)
    for (const r of range.getClientRects()) {
      if (x >= r.left - 4 && x <= r.right + 4 && y >= r.top - 4 && y <= r.bottom + 4) return true
    }
  }
  return false
}

const topOpenSheet = () => {
  if (document.querySelector("dialog[data-top-layer][open]")) return null
  const layers = []
  window.dispatchEvent(new CustomEvent("ontic:open-layers", {detail: layers}))
  if (layers.length) return layers.at(-1).el
  const open = [...document.querySelectorAll(".o-sheet[data-state=open]")]
  return open.at(-1) || null
}

const normalizeWheel = e => {
  const mult = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? window.innerWidth : 1
  return [e.deltaX * mult, e.deltaY * mult]
}

export const swallowNextClick = () => {
  let done = false
  const finish = () => {
    if (done) return
    done = true
    window.removeEventListener("click", eat, true)
    clearTimeout(timer)
  }
  const eat = e => {
    if (!e.isTrusted) return
    e.preventDefault()
    e.stopImmediatePropagation()
    finish()
  }
  window.addEventListener("click", eat, true)
  const timer = setTimeout(finish, 120)
}

const settleTransform = (el, onDone) => {
  if (!el) {
    onDone?.()
    return
  }
  if (reducedMotion()) {
    el.style.removeProperty("transition")
    el.style.removeProperty("transform")
    onDone?.()
    return
  }
  let finished = false
  const clear = () => {
    if (finished) return
    finished = true
    el.removeEventListener("transitionend", clear)
    clearTimeout(timer)
    el.style.removeProperty("transition")
    el.style.removeProperty("transform")
    onDone?.()
  }
  el.style.transition = "transform var(--o-dur-enter) var(--o-ease-out)"
  el.style.transform = "translate3d(0, 0, 0)"
  el.addEventListener("transitionend", clear, {once: true})
  const timer = setTimeout(clear, 260)
}

const clearTransform = el => {
  if (!el) return
  el.style.removeProperty("transition")
  el.style.removeProperty("transform")
}

const animateEnter = (el, direction) => {
  if (!el || !direction || reducedMotion()) return
  el.style.transition = "none"
  el.style.transform = `translate3d(${direction * 24}px, 0, 0)`
  // Flush starting position before animating to rest.
  void el.offsetWidth
  let finished = false
  const clear = () => {
    if (finished) return
    finished = true
    el.removeEventListener("transitionend", clear)
    clearTimeout(timer)
    el.style.removeProperty("transition")
    el.style.removeProperty("transform")
  }
  el.style.transition = "transform var(--o-dur-fast) var(--o-ease-out)"
  el.style.transform = "translate3d(0, 0, 0)"
  el.addEventListener("transitionend", clear, {once: true})
  const timer = setTimeout(clear, 220)
}

export const attachImageZoom = (pan, {onZoomChange} = {}) => {
  const image = pan.querySelector("img") || pan.firstElementChild
  const sheet = pan.closest(".o-sheet")
  const resetBtn = () => (sheet ? document.getElementById(sheet.id + "-reset") : null)
  const ac = new AbortController()
  const {signal} = ac

  let scale = 1
  let base = null
  let pinch = null
  let wheelZoom = null
  let tap = null
  let suppressClickUntil = 0
  let panDrag = null

  const isZoomed = () => scale > 1.05

  const suppressClick = () => {
    suppressClickUntil = performance.now() + 200
    tap = null
  }

  const detachPanListeners = () => {
    window.removeEventListener("pointermove", onPanMove)
    window.removeEventListener("pointerup", onPanEnd)
    window.removeEventListener("pointercancel", onPanEnd)
  }

  const endPanDrag = () => {
    if (!panDrag) return
    const moved = panDrag.moved
    panDrag = null
    delete pan.dataset.dragging
    detachPanListeners()
    if (moved) {
      suppressClick()
      swallowNextClick()
    }
  }

  function onPanMove(e) {
    if (!panDrag || e.pointerId !== panDrag.id) return
    const dx = e.clientX - panDrag.x
    const dy = e.clientY - panDrag.y
    if (!panDrag.moved) {
      if (Math.hypot(dx, dy) < 5) return
      panDrag.moved = true
      pan.dataset.dragging = "true"
    }
    e.preventDefault()
    pan.scrollLeft = panDrag.sl - dx
    pan.scrollTop = panDrag.st - dy
  }

  function onPanEnd(e) {
    if (panDrag && e.pointerId === panDrag.id) endPanDrag()
  }

  const fit = ({keepPinch = false, keepWheelZoom = false} = {}) => {
    tap = null
    scale = 1
    base = null
    if (!keepPinch) pinch = null
    if (!keepWheelZoom) wheelZoom = null
    if (panDrag) {
      detachPanListeners()
      panDrag = null
    }
    delete pan.dataset.zoomed
    delete pan.dataset.dragging
    const reset = resetBtn()
    if (reset) reset.hidden = true
    pan.style.removeProperty("width")
    pan.style.removeProperty("height")
    pan.scrollLeft = 0
    pan.scrollTop = 0
    if (image) {
      for (const key of ["width", "max-width", "max-block-size", "cursor"]) {
        image.style.removeProperty(key)
      }
    }
    onZoomChange?.(false)
  }

  const apply = (next, cx, cy, {center = false, keepPinch = false, keepWheelZoom = false} = {}) => {
    if (!image) return
    if (!keepPinch) pinch = null
    if (!keepWheelZoom) wheelZoom = null
    const clamped = Math.min(4, Math.max(1, next))
    if (clamped <= 1.05) return fit({keepPinch, keepWheelZoom})
    const prev = scale
    if (!base) {
      const box = image.getBoundingClientRect()
      if (box.width < 1 || box.height < 1) return
      base = {w: box.width, h: box.height}
      pan.style.width = base.w + "px"
      pan.style.height = base.h + "px"
      image.style.maxBlockSize = "none"
      image.style.maxWidth = "none"
      image.style.cursor = "zoom-out"
    }
    scale = clamped
    const rect = pan.getBoundingClientRect()
    const px = pan.scrollLeft + (cx - rect.left)
    const py = pan.scrollTop + (cy - rect.top)
    image.style.width = Math.round(base.w * scale) + "px"
    const reset = resetBtn()
    if (reset) reset.hidden = false
    pan.dataset.zoomed = "true"
    const ratio = scale / prev
    if (center) {
      pan.scrollLeft = px * ratio - pan.clientWidth / 2
      pan.scrollTop = py * ratio - pan.clientHeight / 2
    } else {
      pan.scrollLeft = px * ratio - (cx - rect.left)
      pan.scrollTop = py * ratio - (cy - rect.top)
    }
    onZoomChange?.(true)
  }

  const reset = resetBtn()
  if (reset) reset.addEventListener("click", () => fit(), {signal})

  let watch = null
  if (sheet) {
    watch = new MutationObserver(() => {
      if (sheet.dataset.state !== "open") fit()
    })
    watch.observe(sheet, {attributes: true, attributeFilter: ["data-state"]})
  }

  // Double-tap / double-click toggles 3x zoom centered on the tapped point.
  if (image) {
    image.addEventListener(
      "click",
      e => {
        if (performance.now() < suppressClickUntil) return
        const {clientX: x, clientY: y, timeStamp: at} = e
        const last = tap
        tap = {x, y, at}
        if (!last || at - last.at > 350 || Math.hypot(last.x - x, last.y - y) > 28) return
        tap = null
        if (isZoomed()) return fit()
        apply(3, x, y, {center: true})
      },
      {signal}
    )
  }

  // 2-finger pinch zoom on touch screens (Safari gesture* + standard touchmove).
  const span = touches =>
    Math.hypot(touches[0].clientX - touches[1].clientX, touches[0].clientY - touches[1].clientY)

  pan.addEventListener("gesturestart", e => e.preventDefault(), {passive: false, signal})
  pan.addEventListener("gesturechange", e => e.preventDefault(), {passive: false, signal})
  pan.addEventListener(
    "touchstart",
    e => {
      if (e.touches.length === 2) {
        tap = null
        pinch = {d: Math.max(1, span(e.touches)), s: scale}
      } else if (e.touches.length > 2) {
        pinch = null
      }
    },
    {passive: true, signal}
  )
  pan.addEventListener(
    "touchmove",
    e => {
      if (e.touches.length !== 2) return
      e.preventDefault()
      tap = null
      const d = Math.max(1, span(e.touches))
      if (!pinch) {
        pinch = {d, s: scale}
        return
      }
      const cx = (e.touches[0].clientX + e.touches[1].clientX) / 2
      const cy = (e.touches[0].clientY + e.touches[1].clientY) / 2
      apply(pinch.s * (d / pinch.d), cx, cy, {center: false, keepPinch: true})
    },
    {passive: false, signal}
  )
  const endPinch = e => {
    if (e.touches.length < 2) pinch = null
  }
  pan.addEventListener("touchend", endPinch, {signal})
  pan.addEventListener("touchcancel", endPinch, {signal})

  // Trackpad pinch zoom (macOS reports trackpad pinch as ctrlKey wheel).
  pan.addEventListener(
    "wheel",
    e => {
      if (!e.ctrlKey || e.metaKey || e.altKey) return
      e.preventDefault()
      const [, dy] = normalizeWheel(e)
      if (!dy) return
      const at = typeof e.timeStamp === "number" ? e.timeStamp : performance.now()
      if (!wheelZoom || at - wheelZoom.at > STILL_MS || at < wheelZoom.at) {
        wheelZoom = {scale, at}
      } else {
        wheelZoom.at = at
      }
      wheelZoom.scale = Math.min(4, Math.max(1, wheelZoom.scale * Math.exp(-dy * 0.01)))
      apply(wheelZoom.scale, e.clientX, e.clientY, {center: false, keepWheelZoom: true})
    },
    {passive: false, signal}
  )

  // Desktop mouse-drag panning while zoomed in.
  pan.addEventListener(
    "pointerdown",
    e => {
      if (e.pointerType !== "mouse" || e.button !== 0 || !e.isPrimary || !isZoomed()) return
      if (panDrag) detachPanListeners()
      panDrag = {
        id: e.pointerId,
        x: e.clientX,
        y: e.clientY,
        sl: pan.scrollLeft,
        st: pan.scrollTop,
        moved: false
      }
      window.addEventListener("pointermove", onPanMove)
      window.addEventListener("pointerup", onPanEnd)
      window.addEventListener("pointercancel", onPanEnd)
    },
    {signal}
  )

  return {
    fit,
    isZoomed,
    suppressClick,
    destroy() {
      fit()
      watch?.disconnect()
      ac.abort()
    }
  }
}

export const attachGalleryGestures = ({
  sheet,
  stage,
  wheelTarget = sheet,
  ignoreWheelIn = null,
  moveTarget,
  isOpen,
  isZoomed,
  canPrev,
  canNext,
  goPrev,
  goNext,
  close,
  allowPointerDrag = () => true,
  onDragConsume = null,
  holdOnTurn = false
}) => {
  const ac = new AbortController()
  const {signal} = ac

  let touch = null
  let drag = null
  let wheelRun = null
  let holdTimer = null

  const clearHold = () => {
    if (holdTimer) {
      clearTimeout(holdTimer)
      holdTimer = null
    }
    clearTransform(moveTarget())
    clearTransform(sheet)
  }

  const finishTurn = (el, by) => {
    if (holdOnTurn) {
      clearTimeout(holdTimer)
      holdTimer = setTimeout(() => {
        holdTimer = null
        clearTransform(el)
      }, 600)
    } else {
      clearTransform(el)
    }
    if (by > 0) goNext()
    else goPrev()
  }

  // 1. Keyboard ArrowLeft / ArrowRight when this sheet is the top open layer.
  window.addEventListener(
    "keydown",
    e => {
      if (!isOpen() || e.defaultPrevented || e.isComposing) return
      if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return
      if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return
      if (e.target instanceof Element && e.target.closest(FIELD)) return
      if (topOpenSheet() !== sheet) return
      if (e.key === "ArrowLeft" && canPrev()) {
        e.preventDefault()
        goPrev()
      } else if (e.key === "ArrowRight" && canNext()) {
        e.preventDefault()
        goNext()
      }
    },
    {signal}
  )

  // 2. Touch 1-finger horizontal swipe (switch images) + vertical swipe down (close at 1x zoom).
  const cancelTouch = () => {
    if (!touch) return
    const axis = touch.axis
    touch = null
    if (axis === "x") settleTransform(moveTarget())
    else if (axis === "y-close") settleTransform(sheet)
  }

  stage.addEventListener(
    "touchstart",
    e => {
      if (!isOpen() || e.touches.length !== 1 || isZoomed()) return
      const target = e.target instanceof Element ? e.target : null
      if (target && (target.closest(INTERACTIVE) || sideways(target, stage))) return
      const {clientX: x, clientY: y} = e.touches[0]
      if (x < EDGE || x > window.innerWidth - EDGE) return
      touch = {
        x,
        y,
        axis: null,
        fromX: 0,
        fromY: 0,
        startScrollTop: stage.scrollTop,
        path: [{x, y, at: e.timeStamp}]
      }
    },
    {passive: true, signal}
  )

  stage.addEventListener(
    "touchmove",
    e => {
      if (!touch) return
      if (e.touches.length > 1 || isZoomed()) return cancelTouch()
      const cx = e.touches[0].clientX
      const cy = e.touches[0].clientY
      const dx = cx - touch.x
      const dy = cy - touch.y

      if (!touch.axis) {
        if (Math.hypot(dx, dy) < SLOP) {
          if (Math.abs(dx) > 4 && Math.abs(dx) > Math.abs(dy) * 1.2 && (canPrev() || canNext()) && e.cancelable) {
            e.preventDefault()
          }
          return
        }
        if (!window.getSelection()?.isCollapsed) {
          touch = null
          return
        }
        if (Math.abs(dx) > Math.abs(dy) * 1.2 && (canPrev() || canNext())) {
          touch.axis = "x"
          touch.fromX = dx
        } else if (
          dy > 0 &&
          Math.abs(dy) > Math.abs(dx) * 1.2 &&
          touch.startScrollTop <= 1 &&
          stage.scrollTop <= 1
        ) {
          touch.axis = "y-close"
          touch.fromY = dy
        } else {
          touch = null
          return
        }
      }

      touch.path = [...touch.path.filter(p => e.timeStamp - p.at < FLICK_MS), {x: cx, y: cy, at: e.timeStamp}]

      if (touch.axis === "x") {
        if (e.cancelable) e.preventDefault()
        const delta = dx - touch.fromX
        const by = delta < 0 ? 1 : -1
        const allowed = by > 0 ? canNext() : canPrev()
        const el = moveTarget()
        if (el && !reducedMotion()) {
          el.style.transition = "none"
          const tx = allowed ? delta : delta * 0.25
          el.style.transform = `translate3d(${Math.round(tx)}px, 0, 0)`
        }
      } else if (touch.axis === "y-close") {
        if (e.cancelable) e.preventDefault()
        const delta = Math.max(0, dy - touch.fromY)
        if (!reducedMotion()) {
          sheet.style.transition = "none"
          sheet.style.transform = `translate3d(0, ${Math.round(delta)}px, 0)`
        }
      }
    },
    {passive: false, signal}
  )

  const finishTouch = commit => () => {
    if (!touch) return
    const t = touch
    touch = null
    if (t.axis === "x") {
      const last = t.path.at(-1)
      const first = t.path[0]
      const delta = last.x - t.x - t.fromX
      const by = delta < 0 ? 1 : -1
      const way = Math.abs(delta)
      const flick = (first.x - last.x) * by
      const allowed = by > 0 ? canNext() : canPrev()
      const width = stage.clientWidth || window.innerWidth
      const turns = commit && allowed && way >= SWIPE_PX && (flick > FLICK_PX || (flick >= 0 && way > width * 0.28))
      const el = moveTarget()
      if (turns) finishTurn(el, by)
      else settleTransform(el)
    } else if (t.axis === "y-close") {
      const last = t.path.at(-1)
      const first = t.path[0]
      const delta = Math.max(0, last.y - t.y - t.fromY)
      const dt = Math.max(1, last.at - first.at)
      const velocity = (last.y - first.y) / dt
      const shouldClose = commit && (delta >= CLOSE_PX || (delta >= 40 && velocity > CLOSE_FLICK_V))
      if (shouldClose) {
        clearTransform(sheet)
        close()
      } else {
        settleTransform(sheet)
      }
    }
  }

  stage.addEventListener("touchend", finishTouch(true), {signal})
  stage.addEventListener("touchcancel", finishTouch(false), {signal})

  // 3. Desktop pointer/mouse drag left & right (at 1x zoom).
  const cleanupDragListeners = () => {
    window.removeEventListener("pointermove", onPointerMove)
    window.removeEventListener("pointerup", onPointerUp)
    window.removeEventListener("pointercancel", onPointerCancel)
    window.removeEventListener("blur", onPointerBlur)
  }

  const endDrag = commit => {
    if (!drag) return
    const d = drag
    drag = null
    cleanupDragListeners()
    delete stage.dataset.dragging
    if (!d.active) return

    onDragConsume?.()
    swallowNextClick()

    const last = d.path.at(-1)
    const first = d.path[0]
    const delta = last.x - d.x - d.fromX
    const by = delta < 0 ? 1 : -1
    const way = Math.abs(delta)
    const flick = (first.x - last.x) * by
    const allowed = by > 0 ? canNext() : canPrev()
    const turns = commit && allowed && way >= SWIPE_PX && (flick > FLICK_PX || (flick >= 0 && way >= POINTER_PX))
    const el = moveTarget()
    if (turns) finishTurn(el, by)
    else settleTransform(el)
  }

  const onPointerMove = e => {
    if (!drag || e.pointerId !== drag.id) return
    const dx = e.clientX - drag.x
    const dy = e.clientY - drag.y
    if (!drag.active) {
      if (Math.hypot(dx, dy) < SLOP) return
      if (Math.abs(dy) > Math.abs(dx) * 0.8 || !window.getSelection()?.isCollapsed) {
        drag = null
        cleanupDragListeners()
        return
      }
      drag.active = true
      drag.fromX = dx
      stage.dataset.dragging = "true"
      window.getSelection()?.removeAllRanges()
    }
    e.preventDefault()
    drag.path = [...drag.path.filter(p => e.timeStamp - p.at < FLICK_MS), {x: e.clientX, at: e.timeStamp}]
    const delta = dx - drag.fromX
    const by = delta < 0 ? 1 : -1
    const allowed = by > 0 ? canNext() : canPrev()
    const el = moveTarget()
    if (el && !reducedMotion()) {
      el.style.transition = "none"
      const tx = allowed ? delta : delta * 0.25
      el.style.transform = `translate3d(${Math.round(tx)}px, 0, 0)`
    }
  }

  const onPointerUp = e => {
    if (drag && e.pointerId === drag.id) endDrag(true)
  }
  const onPointerCancel = e => {
    if (drag && e.pointerId === drag.id) endDrag(false)
  }
  const onPointerBlur = () => endDrag(false)

  stage.addEventListener(
    "pointerdown",
    e => {
      if (e.pointerType !== "mouse" || e.button !== 0 || !e.isPrimary) return
      if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return
      if (!isOpen() || isZoomed() || !(canPrev() || canNext())) return
      const target = e.target instanceof Element ? e.target : null
      if (target && (target.closest(INTERACTIVE) || sideways(target, stage))) return
      if (!allowPointerDrag(target, e.clientX, e.clientY)) return
      drag = {
        id: e.pointerId,
        x: e.clientX,
        y: e.clientY,
        active: false,
        fromX: 0,
        path: [{x: e.clientX, at: e.timeStamp}]
      }
      window.addEventListener("pointermove", onPointerMove)
      window.addEventListener("pointerup", onPointerUp)
      window.addEventListener("pointercancel", onPointerCancel)
      window.addEventListener("blur", onPointerBlur)
    },
    {signal}
  )

  // 4. macOS trackpad 2-finger horizontal wheel swipe (never triggers browser back/forward).
  wheelTarget.addEventListener(
    "wheel",
    e => {
      if (!isOpen()) {
        wheelRun = null
        return
      }
      if (e.ctrlKey || e.shiftKey || e.altKey || e.metaKey) {
        wheelRun = null
        return
      }
      if (ignoreWheelIn && e.target instanceof Element && e.target.closest(ignoreWheelIn)) return
      const [dx, dy] = normalizeWheel(e)
      if (dx === 0 && dy === 0) return

      const at = typeof e.timeStamp === "number" ? e.timeStamp : performance.now()
      if (wheelRun && (at - wheelRun.at > STILL_MS || at < wheelRun.at)) wheelRun = null

      if (isZoomed()) {
        wheelRun = null
        return
      }

      if (!wheelRun) {
        if (
          Math.abs(dx) <= Math.abs(dy) ||
          (e.target instanceof Element && sideways(e.target, wheelTarget)) ||
          !(canPrev() || canNext())
        ) {
          wheelRun = {axis: "vertical", at}
          return
        }
        wheelRun = {axis: "horizontal", at, way: 0, by: dx > 0 ? 1 : -1, turned: false}
      } else {
        wheelRun.at = at
      }

      if (wheelRun.axis !== "horizontal") return

      // Always prevent horizontal wheel in a multi-item modal gallery so trackpad momentum
      // never falls through to macOS browser history back/forward navigation.
      if (e.cancelable) e.preventDefault()

      if (dx === 0) return
      const by = dx > 0 ? 1 : -1
      if (!wheelRun.turned && by !== wheelRun.by) {
        if (Math.abs(dx) >= Math.abs(dy)) {
          wheelRun.way = 0
          wheelRun.by = by
        } else {
          return
        }
      }
      wheelRun.way += dx * wheelRun.by
      if (wheelRun.turned || wheelRun.way < TRACKPAD_PX) return
      wheelRun.turned = true
      if (wheelRun.by > 0 && canNext()) goNext()
      else if (wheelRun.by < 0 && canPrev()) goPrev()
    },
    {passive: false, signal}
  )

  return {
    reset: clearHold,
    destroy() {
      clearHold()
      cleanupDragListeners()
      drag = null
      touch = null
      wheelRun = null
      ac.abort()
    }
  }
}

// Decision card / AboutSheet gallery controller (#about-body).
export const attachAboutGallery = body => {
  const sheet = body.closest(".o-sheet")
  if (!sheet) return {sync() {}, destroy() {}}

  const prevBtn = () => document.getElementById("about-before")
  const nextBtn = () => document.getElementById("about-next")
  const closeBtn = () => document.getElementById("about-close")
  const resetBtn = () => document.getElementById("about-sheet-reset")
  const hideReset = () => {
    const btn = resetBtn()
    if (btn) btn.hidden = true
  }

  let lastNav = null
  const clickNav = which => {
    lastNav = which
    hideReset()
    const btn = which === "prev" ? prevBtn() : nextBtn()
    if (btn && !btn.disabled) btn.click()
  }

  const gestures = attachGalleryGestures({
    sheet,
    stage: body,
    wheelTarget: sheet,
    ignoreWheelIn: "#about-answer",
    moveTarget: () => body.querySelector("[id^='about-pan-']") || body.firstElementChild,
    isOpen: () => sheet.dataset.state === "open",
    isZoomed: () => Boolean(body.querySelector("[data-zoomed='true']")),
    canPrev: () => {
      const btn = prevBtn()
      return !!btn && !btn.disabled
    },
    canNext: () => {
      const btn = nextBtn()
      return !!btn && !btn.disabled
    },
    goPrev: () => clickNav("prev"),
    goNext: () => clickNav("next"),
    close: () => {
      hideReset()
      closeBtn()?.click()
    },
    allowPointerDrag: (target, x, y) => {
      if (body.dataset.kind === "image") return true
      return !hitText(target, x, y)
    },
    holdOnTurn: true
  })

  return {
    sync() {
      gestures.reset()
      if (body.dataset.kind !== "image" || !body.querySelector("[data-zoomed='true']")) {
        hideReset()
      }
      // Keep focus inside the header if stepping reached the first or last item.
      const active = document.activeElement
      if (lastNav && (!active || active === document.body || active.disabled)) {
        const fallback = lastNav === "next" ? prevBtn() : nextBtn()
        if (fallback && !fallback.disabled) fallback.focus({preventScroll: true})
        else sheet.focus({preventScroll: true})
      }
      lastNav = null
    },
    destroy() {
      gestures.destroy()
    }
  }
}

// Thread & composer image lightbox controller (zoom + multi-image gallery navigation).
export const attachImageViewer = pan => {
  const sheet = pan.closest(".o-sheet")
  const zoom = attachImageZoom(pan)
  if (!sheet || !("gallery" in pan.dataset)) {
    return {
      sync() {},
      destroy() {
        zoom.destroy()
      }
    }
  }

  const ac = new AbortController()
  const {signal} = ac

  const labelEl = document.getElementById(sheet.id + "-label")
  const navEl = document.getElementById(sheet.id + "-nav")
  const prevBtn = document.getElementById(sheet.id + "-prev")
  const nextBtn = document.getElementById(sheet.id + "-next")
  const placeEl = document.getElementById(sheet.id + "-place")
  const closeBtn = document.getElementById(sheet.id + "-close")
  const copyBtn = document.getElementById(sheet.id + "-copy")
  const downloadEl = document.getElementById(sheet.id + "-download")
  const imageEl = document.getElementById(sheet.id + "-full")

  const ownItem = {
    id: sheet.id,
    src: pan.dataset.image || "",
    name: pan.dataset.imageName || "",
    label: labelEl?.textContent?.trim() || imageEl?.alt || "",
    linked: pan.dataset.linked || null,
    width: pan.dataset.width ? Number(pan.dataset.width) : null,
    height: pan.dataset.height ? Number(pan.dataset.height) : null
  }

  let items = [ownItem]
  let index = 0
  let ownIndex = 0

  const discoverItems = () => {
    const scope =
      sheet.closest("#composer-images") ||
      sheet.closest("#entries") ||
      sheet.closest("[data-image-gallery]") ||
      sheet.parentElement
    if (!scope) return [ownItem]
    const buttons = [...scope.querySelectorAll("button[data-lightbox-open]")].filter(
      btn => !btn.closest("[hidden], [inert]")
    )
    if (!buttons.length) return [ownItem]
    return buttons.map(btn => ({
      id: btn.dataset.lightboxOpen,
      src: btn.dataset.gallerySrc || btn.dataset.image || "",
      name: btn.dataset.galleryName || btn.dataset.imageName || "",
      label: btn.dataset.galleryLabel || btn.dataset.galleryName || "",
      linked: btn.dataset.galleryLinked || null,
      width: btn.dataset.galleryWidth ? Number(btn.dataset.galleryWidth) : null,
      height: btn.dataset.galleryHeight ? Number(btn.dataset.galleryHeight) : null
    }))
  }

  const preloadAdjacent = () => {
    for (const offset of [-1, 1]) {
      const adj = items[index + offset]
      if (adj && adj.src && !adj.linked) {
        const img = new Image()
        img.src = adj.src
      }
    }
  }

  const syncNav = () => {
    if (!navEl) return
    const multi = items.length > 1
    navEl.hidden = !multi
    if (placeEl) placeEl.textContent = multi ? `${index + 1} / ${items.length}` : ""
    if (prevBtn) prevBtn.disabled = index <= 0
    if (nextBtn) nextBtn.disabled = index >= items.length - 1
  }

  const applyItem = (item, direction = 0, {preload = true} = {}) => {
    if (!item) return
    if (labelEl) labelEl.textContent = item.label
    sheet.setAttribute("aria-label", item.label)
    pan.dataset.image = item.src
    pan.dataset.imageName = item.name
    if (copyBtn) {
      copyBtn.dataset.copyImage = item.src
      const copyLabel = copyBtn.closest("[data-image-actions]")?.querySelector("[data-copy-label]")
      if (copyLabel) copyLabel.textContent = ""
    }
    if (downloadEl) {
      downloadEl.setAttribute("href", item.src)
      downloadEl.setAttribute("download", item.name)
    }
    if (imageEl) {
      delete imageEl.dataset.lost
      imageEl.alt = item.label
      if (item.linked && item.width && item.height) {
        imageEl.style.setProperty("--w", item.width + "px")
        imageEl.style.setProperty("--ratio", String(item.width / item.height))
      } else {
        imageEl.style.removeProperty("--w")
        imageEl.style.removeProperty("--ratio")
      }
      if (item.linked) imageEl.dataset.src = item.src
      else delete imageEl.dataset.src
      if (item.src && imageEl.getAttribute("src") !== item.src) {
        imageEl.setAttribute("src", item.src)
      }
      if (direction) animateEnter(imageEl, direction)
    }
    syncNav()
    if (preload) preloadAdjacent()
  }

  const stepTo = (nextIndex, direction = 0) => {
    if (nextIndex < 0 || nextIndex >= items.length || nextIndex === index) return
    const focused = document.activeElement
    zoom.fit()
    index = nextIndex
    applyItem(items[index], direction)
    // Preserve keyboard focus if the button just clicked became disabled at either end.
    if (focused === prevBtn && prevBtn?.disabled) {
      if (nextBtn && !nextBtn.disabled) nextBtn.focus({preventScroll: true})
      else closeBtn?.focus({preventScroll: true})
    } else if (focused === nextBtn && nextBtn?.disabled) {
      if (prevBtn && !prevBtn.disabled) prevBtn.focus({preventScroll: true})
      else closeBtn?.focus({preventScroll: true})
    }
  }

  const onOpen = () => {
    items = discoverItems()
    ownIndex = items.findIndex(item => item.id === sheet.id)
    if (ownIndex < 0) {
      items = [ownItem]
      ownIndex = 0
    }
    index = ownIndex
    syncNav()
    preloadAdjacent()
  }

  const onClose = () => {
    zoom.fit()
    if (index !== ownIndex) {
      index = ownIndex
      applyItem(ownItem, 0, {preload: false})
    }
  }

  if (prevBtn) prevBtn.addEventListener("click", () => stepTo(index - 1, -1), {signal})
  if (nextBtn) nextBtn.addEventListener("click", () => stepTo(index + 1, 1), {signal})

  const stateWatch = new MutationObserver(() => {
    if (sheet.dataset.state === "open") onOpen()
    else onClose()
  })
  stateWatch.observe(sheet, {attributes: true, attributeFilter: ["data-state"]})
  if (sheet.dataset.state === "open") onOpen()

  const gestures = attachGalleryGestures({
    sheet,
    stage: pan,
    wheelTarget: sheet,
    moveTarget: () => imageEl,
    isOpen: () => sheet.dataset.state === "open",
    isZoomed: () => zoom.isZoomed(),
    canPrev: () => index > 0,
    canNext: () => index < items.length - 1,
    goPrev: () => stepTo(index - 1, -1),
    goNext: () => stepTo(index + 1, 1),
    close: () => closeBtn?.click(),
    allowPointerDrag: () => true,
    onDragConsume: () => zoom.suppressClick()
  })

  return {
    sync() {
      if (sheet.dataset.state === "open" && items[index]) {
        applyItem(items[index], 0)
      }
    },
    destroy() {
      stateWatch.disconnect()
      gestures.destroy()
      zoom.destroy()
      ac.abort()
    }
  }
}
