// node --test test/browser/image_gallery.mjs: assets/js/image_gallery.js over a made-up page.
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const source = readFileSync(new URL("../../assets/js/image_gallery.js", import.meta.url), "utf8")
const names = [...source.matchAll(/^export const (\w+)/gm)].map(match => match[1])
const load = Function(
  "window",
  "document",
  "Element",
  "MutationObserver",
  "getComputedStyle",
  "performance",
  "CustomEvent",
  "setTimeout",
  "clearTimeout",
  source.replaceAll("export const", "const") + "\nreturn {" + names + "}"
)

class FakeStyle {
  constructor() {
    this._props = new Map()
  }
  set width(v) {
    this._props.set("width", String(v))
  }
  get width() {
    return this._props.get("width") || ""
  }
  set height(v) {
    this._props.set("height", String(v))
  }
  get height() {
    return this._props.get("height") || ""
  }
  set maxWidth(v) {
    this._props.set("max-width", String(v))
  }
  set maxBlockSize(v) {
    this._props.set("max-block-size", String(v))
  }
  set cursor(v) {
    this._props.set("cursor", String(v))
  }
  set transition(v) {
    this._props.set("transition", String(v))
  }
  set transform(v) {
    this._props.set("transform", String(v))
  }
  setProperty(name, value) {
    this._props.set(name, String(value))
  }
  removeProperty(name) {
    this._props.delete(name)
  }
}

class FakeElement {
  constructor(id = "", {rect = {left: 0, top: 0, width: 400, height: 300}, dataset = {}} = {}) {
    this.id = id
    this.dataset = {...dataset}
    this.style = new FakeStyle()
    this.hidden = false
    this.scrollLeft = 0
    this.scrollTop = 0
    this.scrollWidth = rect.width
    this.clientWidth = rect.width
    this.clientHeight = rect.height
    this.parentElement = null
    this.children = []
    this._rect = rect
    this._listeners = new Map()
    this._matches = new Set()
  }

  append(child) {
    child.parentElement = this
    this.children.push(child)
    return child
  }

  get firstElementChild() {
    return this.children[0] || null
  }

  querySelector(selector) {
    if (selector === "img") return this.children.find(child => child._matches.has("img")) || null
    return null
  }

  closest(selector) {
    for (let node = this; node; node = node.parentElement) {
      if (node._matches.has(selector)) return node
    }
    return null
  }

  getBoundingClientRect() {
    return {...this._rect}
  }

  addEventListener(type, fn, opts) {
    const signal = typeof opts === "object" && opts ? opts.signal : null
    if (signal?.aborted) return
    let set = this._listeners.get(type)
    if (!set) {
      set = new Set()
      this._listeners.set(type, set)
    }
    set.add(fn)
    if (signal) {
      signal.addEventListener("abort", () => set.delete(fn), {once: true})
    }
  }

  removeEventListener(type, fn) {
    this._listeners.get(type)?.delete(fn)
  }

  listenerCount(type) {
    return this._listeners.get(type)?.size || 0
  }

  dispatch(type, init = {}) {
    const event = {
      type,
      target: this,
      cancelable: true,
      defaultPrevented: false,
      preventDefault() {
        this.defaultPrevented = true
      },
      stopImmediatePropagation() {},
      ...init
    }
    for (const fn of [...(this._listeners.get(type) || [])]) {
      fn(event)
    }
    return event
  }
}

function browser() {
  const byId = new Map()
  const win = new FakeElement("window")
  win.innerWidth = 1440
  win.matchMedia = () => ({matches: false})
  win.getSelection = () => ({isCollapsed: true, removeAllRanges() {}})
  win.dispatchEvent = () => {}

  const doc = {
    getElementById: id => byId.get(id) || null,
    querySelector: () => null,
    querySelectorAll: () => []
  }

  class FakeMutationObserver {
    observe() {}
    disconnect() {}
  }

  let now = 1000
  const perf = {now: () => now}
  const mod = load(
    win,
    doc,
    FakeElement,
    FakeMutationObserver,
    () => ({overflowX: "visible", userSelect: "auto"}),
    perf,
    class {
      constructor(type, init) {
        this.type = type
        this.detail = init?.detail
      }
    },
    fn => {
      fn()
      return 1
    },
    () => {}
  )

  const sheet = new FakeElement("lightbox-1", {
    rect: {left: 0, top: 0, width: 800, height: 600},
    dataset: {state: "open"}
  })
  sheet._matches.add(".o-sheet")

  const pan = new FakeElement("lightbox-1-pan", {
    rect: {left: 100, top: 50, width: 400, height: 300}
  })
  const img = new FakeElement("lightbox-1-full", {
    rect: {left: 100, top: 50, width: 400, height: 300}
  })
  img._matches.add("img")
  pan.append(img)
  sheet.append(pan)

  const reset = new FakeElement("lightbox-1-reset")
  reset.hidden = true
  byId.set(reset.id, reset)

  return {
    ...mod,
    window: win,
    sheet,
    pan,
    img,
    reset,
    advance(ms) {
      now += ms
    }
  }
}

const touchPair = (span, cx = 300, cy = 200) => [
  {clientX: cx - span / 2, clientY: cy},
  {clientX: cx + span / 2, clientY: cy}
]

test("slow incremental 2-finger pinch crosses the 1.05 dead zone and preserves baseline until touchend", () => {
  const page = browser()
  const zoom = page.attachImageZoom(page.pan)

  page.pan.dispatch("touchstart", {touches: touchPair(100)})
  page.pan.dispatch("touchmove", {touches: touchPair(102)})
  assert.equal(zoom.isZoomed(), false)
  assert.equal(page.pan.dataset.zoomed, undefined)

  page.pan.dispatch("touchmove", {touches: touchPair(104)})
  assert.equal(zoom.isZoomed(), false)

  // Crossing 1.05 in small 2 px steps must zoom instead of staying stuck at 1x.
  for (let d = 106; d <= 200; d += 2) {
    page.pan.dispatch("touchmove", {touches: touchPair(d)})
  }
  assert.equal(zoom.isZoomed(), true)
  assert.equal(page.pan.dataset.zoomed, "true")
  assert.equal(page.reset.hidden, false)
  assert.equal(page.img.style.width, "800px")

  // Pinching back into the dead zone snaps to 1x while keeping the baseline active until lift.
  page.pan.dispatch("touchmove", {touches: touchPair(102)})
  assert.equal(zoom.isZoomed(), false)
  assert.equal(page.reset.hidden, true)

  page.pan.dispatch("touchmove", {touches: touchPair(150)})
  assert.equal(zoom.isZoomed(), true)
  assert.equal(page.img.style.width, "600px")

  // Lifting fingers ends the pinch so the next pinch starts from the current 1.5x scale.
  page.pan.dispatch("touchend", {touches: []})
  page.pan.dispatch("touchstart", {touches: touchPair(100)})
  page.pan.dispatch("touchmove", {touches: touchPair(120)})
  assert.equal(page.img.style.width, "720px")

  zoom.destroy()
})

test("slow 2-finger pinch without a prior touchstart also preserves baseline across the dead zone", () => {
  const page = browser()
  const zoom = page.attachImageZoom(page.pan)

  for (let d = 100; d <= 160; d += 3) {
    page.pan.dispatch("touchmove", {touches: touchPair(d)})
  }
  assert.equal(zoom.isZoomed(), true)
  assert.equal(page.img.style.width, "640px")

  zoom.destroy()
})

test("small trackpad pinch wheel deltas accumulate across the 1.05 dead zone", () => {
  const page = browser()
  const zoom = page.attachImageZoom(page.pan)

  let t = 100
  const pinchWheel = deltaY => {
    t += 16
    return page.pan.dispatch("wheel", {
      ctrlKey: true,
      deltaMode: 0,
      deltaX: 0,
      deltaY,
      clientX: 300,
      clientY: 200,
      timeStamp: t
    })
  }

  // Three tiny steps stay inside 1.05 (exp(0.015 * 3) = 1.046).
  for (let i = 0; i < 3; i++) {
    const ev = pinchWheel(-1.5)
    assert.equal(ev.defaultPrevented, true)
    assert.equal(zoom.isZoomed(), false)
  }

  // Fourth step crosses 1.05 (exp(0.06) = 1.062) and enters zoom.
  pinchWheel(-1.5)
  assert.equal(zoom.isZoomed(), true)
  assert.equal(page.pan.dataset.zoomed, "true")
  assert.equal(page.reset.hidden, false)

  // Continue small deltas to ~2x (total deltaY ~ -69.3 => exp(0.693) = 2.0).
  for (let i = 0; i < 32; i++) {
    pinchWheel(-2)
  }
  assert.equal(page.img.style.width, "806px")

  // After stillness, small deltas continue smoothly from the zoomed scale.
  t += 400
  pinchWheel(-5)
  assert.equal(page.img.style.width, "847px")

  // Pinching back down past 1.05 snaps to 1x while still allowing immediate re-zoom in the same gesture.
  pinchWheel(120)
  assert.equal(zoom.isZoomed(), false)
  assert.equal(page.reset.hidden, true)
  for (let i = 0; i < 4; i++) {
    pinchWheel(-1.5)
  }
  assert.equal(zoom.isZoomed(), true)

  // Clicking Reset returns cleanly to 1x and clears wheel accumulation.
  page.reset.dispatch("click")
  assert.equal(zoom.isZoomed(), false)
  assert.equal(page.reset.hidden, true)
  assert.equal(page.img.style.width, "")

  // After stillness, dead-zone residue does not carry over across separate gestures.
  pinchWheel(-2)
  pinchWheel(-2)
  assert.equal(zoom.isZoomed(), false)
  t += 400
  pinchWheel(-2)
  assert.equal(zoom.isZoomed(), false)

  zoom.destroy()
})

test("wheel gesture locks vertical axis until stillness so horizontal drift never switches images", () => {
  const page = browser()
  let prevCalls = 0
  let nextCalls = 0

  const gestures = page.attachGalleryGestures({
    sheet: page.sheet,
    stage: page.pan,
    wheelTarget: page.sheet,
    moveTarget: () => page.img,
    isOpen: () => page.sheet.dataset.state === "open",
    isZoomed: () => false,
    canPrev: () => true,
    canNext: () => true,
    goPrev: () => {
      prevCalls += 1
    },
    goNext: () => {
      nextCalls += 1
    },
    close: () => {}
  })

  const wheel = (deltaX, deltaY, timeStamp) =>
    page.sheet.dispatch("wheel", {
      deltaMode: 0,
      deltaX,
      deltaY,
      timeStamp,
      target: page.pan
    })

  // Start scrolling vertically, then drift strongly sideways within STILL_MS (300 ms).
  assert.equal(wheel(0, 24, 100).defaultPrevented, false)
  assert.equal(wheel(12, 18, 120).defaultPrevented, false)
  assert.equal(wheel(45, 4, 140).defaultPrevented, false)
  assert.equal(wheel(50, 0, 160).defaultPrevented, false)
  assert.equal(wheel(60, 0, 180).defaultPrevented, false)
  assert.equal(nextCalls, 0)
  assert.equal(prevCalls, 0)

  // After stillness (> 300 ms), a fresh horizontal gesture locks horizontal and switches once.
  assert.equal(wheel(45, 0, 520).defaultPrevented, true)
  assert.equal(nextCalls, 0)
  // Slight vertical wobble mid-swipe stays locked horizontal and still completes the turn.
  assert.equal(wheel(40, 45, 536).defaultPrevented, true)
  assert.equal(nextCalls, 1)
  // Momentum events in the same gesture stay prevented and do not switch a second time.
  assert.equal(wheel(60, 0, 552).defaultPrevented, true)
  assert.equal(nextCalls, 1)

  gestures.destroy()
})

test("fit() during an active zoomed mouse pan removes all window pan-drag listeners", () => {
  const page = browser()
  const zoom = page.attachImageZoom(page.pan)

  // Double-click to enter 3x zoom.
  page.img.dispatch("click", {clientX: 250, clientY: 180, timeStamp: 100})
  page.img.dispatch("click", {clientX: 250, clientY: 180, timeStamp: 200})
  assert.equal(zoom.isZoomed(), true)

  // Start mouse pan drag and move past the 5 px threshold.
  page.pan.dispatch("pointerdown", {
    pointerType: "mouse",
    button: 0,
    isPrimary: true,
    pointerId: 7,
    clientX: 250,
    clientY: 180
  })
  assert.equal(page.window.listenerCount("pointermove"), 1)
  assert.equal(page.window.listenerCount("pointerup"), 1)
  assert.equal(page.window.listenerCount("pointercancel"), 1)

  page.window.dispatch("pointermove", {pointerId: 7, clientX: 220, clientY: 160})
  assert.equal(page.pan.dataset.dragging, "true")

  // fit() during active pan must detach all three window listeners before clearing panDrag.
  zoom.fit()
  assert.equal(zoom.isZoomed(), false)
  assert.equal(page.pan.dataset.dragging, undefined)
  assert.equal(page.window.listenerCount("pointermove"), 0)
  assert.equal(page.window.listenerCount("pointerup"), 0)
  assert.equal(page.window.listenerCount("pointercancel"), 0)

  // Later pointer events on window do not move scroll or re-enter dragging.
  page.window.dispatch("pointermove", {pointerId: 7, clientX: 100, clientY: 100})
  assert.equal(page.pan.scrollLeft, 0)
  assert.equal(page.pan.dataset.dragging, undefined)

  zoom.destroy()
})
