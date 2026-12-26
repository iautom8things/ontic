// Annotate page (OnticWeb.PageSnap): the right-click menu on any page, the
// picker, the picture and where it goes. Ontic.app takes the picture of the
// page as it stands; any other browser gets a fresh render from the server.
import {picker, source, name} from "../../priv/parts/picker.js"

const root = document.documentElement
const dark = () => (root.dataset.theme || (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light")) === "dark"
const phone = () => matchMedia("(max-width: 760px)").matches
const main = () => document.getElementById("main")
const frames = () => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))
export const nativeSnap = () => window.webkit?.messageHandlers?.onticSnap
const overlays = {tickets: "bw-quick-drawer", artifacts: "artifacts-sheet", diff: "diff-sheet", info: "session-info"}
const activeOverlay = () => Object.keys(overlays).find(key => {
  const el = document.getElementById(overlays[key])
  return el?.dataset.state === "open" && seen(el)
})
const FIELD = "input, textarea, select, [contenteditable]"
// What covers the page on the way here and must be gone from the
// picture: the invoking context menu or command sheet. Keep preferences visible.
const COVERS = "[data-kind=menu][data-x][data-state=open], #palette, #more-sheet"
const seen = el => el.checkVisibility ? el.checkVisibility({checkVisibilityCSS: true, checkOpacity: true}) : el.getClientRects().length > 0

// The small JPEG a composer draws for an attachment, as its own uploads make.
const thumbnail = async file => {
  const image = await createImageBitmap(file)
  const scale = Math.min(1, 512 / Math.max(image.width, image.height))
  const canvas = document.createElement("canvas")
  canvas.width = Math.max(1, Math.round(image.width * scale))
  canvas.height = Math.max(1, Math.round(image.height * scale))
  const ctx = canvas.getContext("2d")
  ctx.imageSmoothingQuality = "high"
  ctx.drawImage(image, 0, 0, canvas.width, canvas.height)
  image.close()
  return new Promise(done => canvas.toBlob(done, "image/jpeg", 0.82))
}

export const PageSnap = {
  mounted() {
    this.listeners = new AbortController()
    const options = {signal: this.listeners.signal}
    window.addEventListener("ontic:snap", e => e.detail?.part ? this.part() : this.begin(), options)
    // After every list's own listener has had the click: one that
    // opened its menu prevented the browser's, and ends with
    // Annotate page itself. A text field, selected text and Shift
    // keep the browser's menu.
    window.addEventListener("contextmenu", e => this.menu(e), options)
    this.el.addEventListener("annotator:captured", () => {
      this.page = {...this.page, full: false, fresh: false, element: null, viewport: {w: innerWidth, h: innerHeight}}
      this.pushEventTo(this.el, "captured", {})
    }, options)
    this.el.addEventListener("annotator:area", e => this.shoot(e.detail), options)
    this.el.addEventListener("annotator:part", e => this.again(e.detail.comment), options)
    this.el.addEventListener("annotator:attach", e => this.send(e.detail), options)
    this.el.querySelector("[data-pick-stop]").addEventListener("click", () => this.stop(), options)
    this.el.querySelector("[data-pick-words]").addEventListener("pointerenter", () => {
      if (!phone()) this.move()
    }, options)
    this.el.querySelector("[data-pick-move]").addEventListener("click", () => this.move(), options)
  },
  destroyed() {
    this.listeners.abort()
    this.stop()
    delete root.dataset.snapping
    if (this.url) URL.revokeObjectURL(this.url)
  },
  menu(e) {
    if (e.defaultPrevented || this.stopPick || document.getElementById("annotator")) return
    const pointer = e.clientX || e.clientY
    if (e.shiftKey && pointer) return
    const t = e.target
    if (!(t instanceof Element) || t.closest(FIELD) || t.closest("[data-snap-ui], [role=menu]")) return
    if (window.getSelection()?.toString().trim()) return
    e.preventDefault()
    const r = t.getBoundingClientRect()
    const x = pointer ? e.clientX : r.left + 16, y = pointer ? e.clientY : Math.min(r.bottom, innerHeight)
    this.pushEventTo(this.el, "menu", {x: Math.round(x), y: Math.round(y), href: t.closest("a[href]")?.href || null})
  },
  // The picker over the page. data-picking tells .Keys that Escape
  // is the picker's, so it neither closes a sheet nor stops a turn.
  async part() {
    if (this.stopPick || this.busy || document.getElementById("annotator")) return
    const box = this.el.querySelector("[data-pick-box]"), label = this.el.querySelector("[data-pick-label]")
    this.hint(phone() && document.querySelector(".o-sheet[data-state=open]") ? "top" : "bottom")
    root.dataset.picking = ""
    this.stopPick = picker(document, {
      box, label,
      skip: el => el === root || el === document.body || !!el.closest("[data-snap-ui], dialog[data-top-layer]"),
      tag: el => name(el) + (el.id ? ` #${el.id}` : ""),
      onPick: (picked, el) => {
        this.stop()
        if (picked) this.begin({...picked, source: source(el), top: main()?.contains(el) ? main().scrollTop : 0})
      },
    })
  },
  // On the desk the hint floats over the page's column, above what is
  // docked at the bottom. On the phone, where nothing can hover it away, it
  // stands in for the dock at the dock's own height, so it covers none of
  // the page, and opens at the top over a bottom sheet.
  hint(side) {
    const hint = this.el.querySelector("[data-pick-hint]"), column = main()?.getBoundingClientRect()
    const docks = [...document.querySelectorAll("[data-band=bottom]")].filter(seen).map(el => el.getBoundingClientRect().top)
    const dock = Math.round(innerHeight - Math.min(innerHeight, ...docks)), bottom = side === "bottom"
    hint.dataset.side = side
    hint.style.left = `${column?.left ?? 0}px`
    hint.style.bottom = bottom && !phone() ? `${dock + 12}px` : ""
    hint.style.minHeight = bottom && phone() ? `${dock}px` : ""
    hint.hidden = false
  },
  move() { this.hint(this.el.querySelector("[data-pick-hint]").dataset.side === "top" ? "bottom" : "top") },
  stop() {
    this.stopPick?.()
    this.stopPick = null
    delete root.dataset.picking
    this.el.querySelector("[data-pick-hint]").hidden = true
  },
  // From the annotator back to the page, to tap a part of it. What
  // they wrote so far comes back with the next picture.
  again(comment) {
    this.kept = comment
    this.pushEventTo(this.el, "close", {}, () => this.part())
  },
  // Waits until the menu or sheet they came from has left the page.
  async settled() {
    const until = Date.now() + 1000
    await frames()
    while (Date.now() < until && [...document.querySelectorAll(COVERS)].some(seen)) await frames()
    await frames()
  },
  async begin(element = null) {
    if (this.busy || this.stopPick || document.getElementById("annotator")) return
    this.busy = true
    try {
      await this.settled()
      const m = main(), composer = document.getElementById("composer")
      const thread = location.pathname.startsWith("/chat/") && composer?.querySelector("#composer-image-picker") ? composer.dataset.thread : null
      this.page = {
        element, thread, overlay: activeOverlay(),
        path: location.pathname + location.search,
        title: document.title.replace(/ · Ontic$/, "").replace(/^\(\d+\) /, ""),
        theme: dark() ? "dark" : "light",
        viewport: {w: innerWidth, h: innerHeight},
        scroll: !m ? 0 : m.scrollTop > 0 && m.scrollTop + m.clientHeight >= m.scrollHeight - 4 ? "end" : Math.round(m.scrollTop),
        full: false, fresh: false,
      }
      const src = await this.native(false)
      const {title, theme, fresh, viewport} = this.page
      this.pushEventTo(this.el, "open", {title, theme, fresh, thread, overlay: this.page.overlay, width: viewport.w, about: element?.label}, () => {
        if (this.kept) { document.getElementById("annotator-comment").value = this.kept; this.kept = null }
        if (src) this.show(src, this.boxes(null))
        else this.render(false)
      })
    } finally { this.busy = false }
  },
  // The annotator's Viewport and Full page, and its Retry.
  async shoot({full, restore}) {
    // Only a successfully drawn image changes the source and notice. Restoring
    // the previous drawing only needs to put its area back.
    this.page = {...this.page, full}
    if (restore) return
    const src = this.page.fresh ? null : await this.native(full)
    if (!this.page || this.page.full !== full) return
    if (src) this.show(src, this.boxes(null))
    else this.render(full)
  },
  // Ontic.app draws the page as it stands, with the annotator hidden
  // for the moment it takes; null anywhere else, or when it fails.
  async native(full) {
    if (!nativeSnap()) return null
    const m = main(), top = m?.scrollTop
    root.dataset.snapping = ""
    try {
      await frames()
      const height = full && m ? innerHeight + m.scrollHeight - m.clientHeight : innerHeight
      return "data:image/png;base64," + await nativeSnap().postMessage({full, height})
    } catch (_) {
      return null
    } finally {
      delete root.dataset.snapping
      if (m) m.scrollTop = top
    }
  },
  // The server's fresh render, and where the picked part landed in it.
  async render(full) {
    const {path, theme, viewport, scroll, element} = this.page
    const page = this.page
    this.tell("wait")
    try {
      const response = await fetch("/snaps/page", {
        method: "POST",
        headers: {"content-type": "application/json", "x-csrf-token": this.csrf()},
        body: JSON.stringify({path, theme, scroll, overlay: page.overlay, full_page: full, width: viewport.w, height: viewport.h, pick: element?.selector}),
      })
      if (!response.ok || response.headers.get("content-type") !== "image/png") throw response.status
      const rect = JSON.parse(response.headers.get("x-snap-rect") || "null")
      const blob = await response.blob()
      if (page !== this.page || page.full !== full) return
      this.show(URL.createObjectURL(blob), rect ? this.boxes(rect) : [], {fresh: true})
    } catch (_) {
      if (page === this.page && page.full === full) this.tell("failed")
    }
  },
  // The picked part's box in the picture's pixels, a little outside
  // it. `rect` is where it sits in a fresh render; the page itself
  // has it where they tapped, or further down in a full page.
  boxes(rect) {
    const {element, full, viewport} = this.page
    if (!element) return []
    const r = rect || {...element.rect, y: element.rect.y + (full ? element.top : 0)}
    return [{x: r.x - 4, y: r.y - 4, w: r.w + 8, h: r.h + 8, of: viewport.w}]
  },
  show(src, boxes, {fresh = false} = {}) {
    const page = this.page
    const current = () => this.page === page && this.el.isConnected
    // Keep the previous URL and chip until the annotator has drawn the replacement.
    const finish = loaded => {
      if (!fresh) return
      if (!loaded || !current()) return URL.revokeObjectURL(src)
      if (this.url) URL.revokeObjectURL(this.url)
      this.url = src
      if (!page.fresh) this.pushEventTo(this.el, "fresh", {})
      page.fresh = true
    }
    if (!this.tell("image", {src, boxes, current, finish})) finish(false)
  },
  tell(what, detail) { return document.getElementById("annotator-body")?.dispatchEvent(new CustomEvent("annotator:" + what, {detail})) },
  csrf() { return document.querySelector("meta[name='csrf-token']").content },
  // Where the picture was taken, as the composer's chip carries it.
  chip() {
    const {element, title, path, theme, viewport, fresh, full} = this.page
    const page = {kind: element ? "element" : "page", label: title, path, theme, viewport, fresh, full}
    if (!element) return page
    const {label, selector, text, html, rect, source} = element
    return {...page, name: label, selector, text, html, rect, source}
  },
  async send({files, comment}) {
    const to = document.getElementById("annotator-to")?.dataset.to
    if (to === "this") {
      window.dispatchEvent(new CustomEvent("ontic:attach", {detail: {thread: this.page.thread, files, chip: this.chip(), text: comment}}))
      return this.pushEventTo(this.el, "close", {})
    }
    try {
      const form = new FormData()
      form.append("target", to)
      form.append("comment", comment)
      form.append("chip", JSON.stringify(this.chip()))
      if (files[0]) {
        form.append("png", files[0])
        form.append("thumb", await thumbnail(files[0]))
      }
      const response = await fetch("/snaps", {method: "POST", headers: {"x-csrf-token": this.csrf()}, body: form})
      if (!response.ok) throw response.status
      const {path} = await response.json()
      const link = document.getElementById("page-snap-go")
      link.setAttribute("href", path)
      link.click()
    } catch (_) { this.tell("unsent") }
  },
}
