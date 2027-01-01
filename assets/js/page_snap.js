// Annotate page (OnticWeb.PageSnap): the right-click menu on any page, the
// picker, the picture and where it goes. Ontic.app takes the picture of the
// page as it stands; for any other browser the server draws the copy of the
// page this one sends (page_copy.js). A widget's Snap and draw comes here too.
import {pageCopy, roomAbove} from "./page_copy.js"
import * as drawings from "./drawings.js"
import {selectionBar} from "./selection_bar.js"
import {copyImages, imageAt} from "./images.js"
import {picker, source, name} from "../../priv/parts/picker.js"

const root = document.documentElement
const dark = () => (root.dataset.theme || (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light")) === "dark"
const phone = () => matchMedia("(max-width: 760px)").matches
const pageTitle = () => document.title.replace(/ · Ontic$/, "").replace(/^\(\d+\) /, "")
const main = () => document.getElementById("main")
const frames = () => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))
export const nativeSnap = () => window.webkit?.messageHandlers?.onticSnap
const FIELD = "input, textarea, select, [contenteditable]"
// What covers the page on the way here and must be gone from the
// picture: the invoking context menu or closing command sheet. Keep open
// modals (such as Search when annotated directly) and preferences visible.
const COVERS = "[data-kind=menu][data-x][data-state=open], #palette:not([data-state=open]), #more-sheet"
// The thread they are in: the one whose composer is on the page, or a linked
// machine's, whose messages go there.
const here = () => {
  const linked = location.pathname.match(/^\/instances\/([^/]+)\/chat\/([^/]+)$/)
  if (linked) return "peer:" + linked.slice(1).map(decodeURIComponent).join("/")
  const composer = document.getElementById("composer")
  return composer?.querySelector("#composer-image-picker") ? composer.dataset.thread : null
}
// The decision in view: the dialog's, else the last one on the page.
const decision = () => {
  const asks = [...document.querySelectorAll("[phx-click=answer_decision_ask], [phx-click=att_decide]")].filter(seen)
  const ask = asks.find(el => el.closest("#shell-quick-act-sheet")) || asks.at(-1)
  // One of a linked machine goes by its row here.
  return ask?.getAttribute("phx-value-row") || ask?.getAttribute("phx-value-id") || null
}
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

// Holds the annotator in the browser's top layer, over every sheet, menu and
// expanded widget, and gives the focus back to what had it.
export const TopLayer = {
  mounted() {
    this.back = document.activeElement
    // An expanded widget keeps Escape for itself. It is the annotator's now.
    this.picking = root.dataset.picking
    delete root.dataset.picking
    this.el.addEventListener("cancel", e => e.preventDefault())
    this.el.showModal()
  },
  destroyed() {
    if (this.picking && document.querySelector("dialog:modal")) root.dataset.picking = this.picking
    if (this.back?.isConnected && document.activeElement === document.body) this.back.focus({preventScroll: true})
  },
}

export const PageSnap = {
  mounted() {
    this.listeners = new AbortController()
    const options = {signal: this.listeners.signal}
    window.addEventListener("ontic:snap", e => {
      if (e.detail?.part) this.part()
      else if (e.detail?.quote) this.begin({quote: e.detail.quote})
      else this.begin({widget: e.detail?.widget})
    }, options)
    this.handleEvent("part:snapped", ({part, png}) => {
      if (this.page?.widget?.part === part) this.show("data:image/png;base64," + png, [])
    })
    this.handleEvent("part:snap_failed", ({part}) => {
      if (this.page?.widget?.part === part) this.tell("failed")
    })
    // They closed it. What they drew stays, to bring back from the next one.
    this.handleEvent("annotator:closed", () => drawings.opened.set(null))
    window.addEventListener("ontic:stop-picking", () => { if (this.stopPick) this.stop() }, options)
    // After every list's own listener has had the click: one that
    // opened its menu prevented the browser's, and ends with
    // Annotate page itself. A text field, selected text and Shift
    // keep the browser's menu.
    window.addEventListener("contextmenu", e => this.menu(e), options)
    // Global two-finger tap on touch screens opens the page context menu
    // (Annotate page + Comment on a part) on every screen.
    window.addEventListener("ontic:page-menu", e => this.touchMenu(e.detail), options)
    this.el.addEventListener("annotator:captured", () => {
      this.page = {...this.page, full: false, element: null, viewport: {w: innerWidth, h: innerHeight}}
      this.pushEventTo(this.el, "captured", {})
    }, options)
    this.el.addEventListener("annotator:area", e => this.shoot(e.detail), options)
    this.el.addEventListener("annotator:drawing", e => this.remember(e.detail), options)
    this.el.addEventListener("annotator:earlier", () => this.earlier && this.restore(this.earlier), options)
    this.el.addEventListener("annotator:part", e => this.again(e.detail.comment), options)
    this.el.addEventListener("annotator:attach", e => this.send(e.detail), options)
    this.el.querySelector("[data-pick-stop]").addEventListener("click", () => this.stop(), options)
    this.el.querySelector("[data-pick-words]").addEventListener("pointerenter", () => {
      if (!phone()) this.move()
    }, options)
    this.el.querySelector("[data-pick-move]").addEventListener("click", () => this.move(), options)
    selectionBar(this.el.querySelector("#selection-bar"), {
      ...options, title: pageTitle, comment: quote => this.begin({quote}),
      off: () => this.stopPick || document.getElementById("annotator"),
    })
    copyImages({
      ...options, toast: what => this.pushEvent("shell_copied", {what}),
      off: () => this.stopPick || document.getElementById("annotator"),
    })
    this.reopen()
  },
  // Ontic restarted under an open annotator, so the server forgot it.
  reconnected() { this.reopen() },
  destroyed() {
    this.listeners.abort()
    this.stop()
    delete root.dataset.snapping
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
    this.pushEventTo(this.el, "menu", {x: Math.round(x), y: Math.round(y), href: t.closest("a[href]")?.href || null, image: imageAt(t), thread: !t.closest("#rail")})
  },
  touchMenu({x, y, target} = {}) {
    if (this.stopPick || document.getElementById("annotator")) return
    const t = target instanceof Element ? target : document.body
    if (t.closest("[data-snap-ui], [role=menu]")) return
    this.pushEventTo(this.el, "menu", {
      x: Math.round(x || innerWidth / 2),
      y: Math.round(y || innerHeight / 2),
      href: t.closest("a[href]")?.href || null,
      image: imageAt(t),
      thread: !t.closest("#rail"),
    })
  },
  // The picker over the page. data-picking tells .Keys that Escape
  // is the picker's, so it neither closes a sheet nor stops a turn.
  async part() {
    if (this.stopPick || this.busy || document.getElementById("annotator")) return
    // An expanded widget or still-open modal top-layer dialog (Search, Shortcuts)
    // sits in the top layer over the element picker, so annotate directly.
    const modalOpen = [...document.querySelectorAll("dialog:modal:not([data-snap-ui] *)")].some(d => {
      const id = d.dataset.topLayer
      return !id || document.getElementById(id)?.dataset.state === "open"
    })
    if (modalOpen) return this.begin()
    const box = this.el.querySelector("[data-pick-box]"), label = this.el.querySelector("[data-pick-label]")
    this.hint(phone() && document.querySelector(".o-sheet[data-state=open]") ? "top" : "bottom")
    root.dataset.picking = ""
    this.stopPick = picker(document, {
      box, label,
      skip: el => el === root || el === document.body || !!el.closest("[data-snap-ui], dialog[data-top-layer]"),
      tag: el => name(el) + (el.id ? ` #${el.id}` : ""),
      onPick: (picked, el) => {
        this.stop()
        if (picked) this.begin({element: {...picked, source: source(el), top: main()?.contains(el) ? main().scrollTop - roomAbove() : 0}})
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
  async begin({element = null, widget = null, quote = null} = {}) {
    if (this.busy || document.getElementById("annotator")) return
    // Annotate page while they pick ends the pick and takes the whole page.
    if (this.stopPick) this.stop()
    this.busy = true
    try {
      await this.settled()
      const page = this.page = {
        id: Date.now().toString(36) + Math.random().toString(36).slice(2),
        element, widget, quote, thread: here(), decision: decision(),
        path: location.pathname + location.search,
        title: widget?.title || pageTitle(),
        theme: widget?.theme || (dark() ? "dark" : "light"),
        viewport: {w: innerWidth, h: innerHeight},
        full: false,
      }
      const src = widget || quote ? null : await this.native(false)
      if (!src && !widget && !quote) page.copy = await pageCopy().catch(() => null)
      this.open(() => {
        if (this.kept) { document.getElementById("annotator-comment").value = this.kept; this.kept = null }
        if (src) this.show(src, this.boxes())
        else this.render(false)
        drawings.newest(page.id, !!quote).then(drawing => {
          this.earlier = drawing
          if (drawing && this.page === page) this.tell("earlier")
        })
      })
    } finally { this.busy = false }
  },
  open(then) {
    const {title, theme, thread, decision, viewport, element, widget, quote} = this.page
    this.pushEventTo(this.el, "open", {title, theme, thread, decision, deciding: !!document.getElementById("shell-quick-act-sheet"), width: viewport.w, about: element?.label, widget: !!widget, quote}, then)
  },
  // Every change is kept at once, so a reload, a closed tab or a crash loses
  // nothing.
  remember({picture, strokes, comment, full}) {
    const {id} = this.page
    drawings.opened.set(id)
    drawings.keep({id, page: this.page, picture, strokes, comment, full})
  },
  async reopen() {
    const id = drawings.opened.get()
    if (!id || document.getElementById("annotator")) return
    const drawing = await drawings.read(id)
    if (drawing?.page.path === location.pathname + location.search) this.restore(drawing)
    else drawings.opened.set(null)
  },
  restore({page, picture, strokes, comment, full}) {
    this.page = {...page, full}
    drawings.opened.set(page.id)
    this.open(() => {
      document.getElementById("annotator-comment").value = comment
      if (picture) this.show(URL.createObjectURL(picture), [], {strokes, full})
      else this.render(full)
    })
  },
  // The annotator's Viewport and Full page, and its Retry.
  async shoot({full, restore}) {
    this.page = {...this.page, full}
    // Going back to the drawing they had only puts its area back.
    if (restore) return
    const page = this.page
    const src = page.widget || page.copy ? null : await this.native(full)
    if (page !== this.page) return
    if (src) this.show(src, this.boxes())
    else this.render(full)
  },
  // Ontic.app draws the page as it stands, with the annotator hidden
  // for the moment it takes; null anywhere else, or when it fails.
  async native(full) {
    if (!nativeSnap()) return null
    const m = main(), top = m?.scrollTop, space = full && document.getElementById("thread-space"), room = space?.style?.height
    root.dataset.snapping = full ? "full" : ""
    if (room) space.style.height = "0px"
    try {
      await frames()
      const height = full && m ? innerHeight + m.scrollHeight - m.clientHeight : innerHeight
      return "data:image/png;base64," + await nativeSnap().postMessage({full, height})
    } catch (_) {
      return null
    } finally {
      delete root.dataset.snapping
      if (room) space.style.height = room
      if (m) m.scrollTop = top
    }
  },
  // The server's picture of the copy, or of the widget.
  async render(full) {
    const page = this.page, {copy, theme, viewport, widget, quote} = page
    // Words they selected need no picture.
    if (quote) return this.tell("words")
    this.tell("wait")
    if (widget) return this.pushEvent("part_snap", widget)
    try {
      if (!copy) throw "copy"
      const form = new FormData()
      form.append("copy", copy, "page.html")
      form.append("shot", JSON.stringify({theme, full, width: viewport.w, height: viewport.h}))
      const draw = () => fetch("/snaps/page", {method: "POST", headers: {"x-csrf-token": this.csrf()}, body: form})
      let response = await draw()
      // Two pictures are taken at a time. Another page's may be in the way.
      for (let n = 0; n < 5 && response.status === 503 && (await response.json()).error === "busy"; n++) {
        await new Promise(done => setTimeout(done, 1000))
        response = await draw()
      }
      if (!response.ok || response.headers.get("content-type") !== "image/png") throw response.status
      const blob = await response.blob()
      if (page === this.page) this.show(URL.createObjectURL(blob), this.boxes())
    } catch (_) {
      if (page === this.page) this.tell("failed")
    }
  },
  // The picked part's box in the picture's pixels, a little outside it: the
  // page has it where they tapped, or further down in a full page.
  boxes() {
    const {element, full, viewport} = this.page
    if (!element) return []
    const r = {...element.rect, y: element.rect.y + (full ? element.top : 0)}
    return [{x: r.x - 4, y: r.y - 4, w: r.w + 8, h: r.h + 8, of: viewport.w}]
  },
  show(src, boxes, extra = {}) {
    const page = this.page
    const current = () => this.page === page && this.el.isConnected
    const finish = () => { if (src.startsWith("blob:")) URL.revokeObjectURL(src) }
    if (!this.tell("image", {src, boxes, current, finish, ...extra})) finish()
  },
  tell(what, detail) { return document.getElementById("annotator-body")?.dispatchEvent(new CustomEvent("annotator:" + what, {detail})) },
  csrf() { return document.querySelector("meta[name='csrf-token']").content },
  // Where the picture was taken, as the composer's chip carries it.
  chip() {
    const {element, title, path, theme, viewport, full, quote} = this.page
    if (quote) return quote
    const page = {kind: element ? "element" : "page", label: title, path, theme, viewport, full}
    if (!element) return page
    const {label, selector, text, html, rect, source} = element
    return {...page, name: label, selector, text, html, rect, source}
  },
  sent() {
    drawings.drop(this.page.id)
    this.pushEventTo(this.el, "close", {})
  },
  async send({files, comment, act, to, choice}) {
    // A drawing brought back can come from another page. Only a field on this one hears the event.
    // A linked thread's field goes by a name of its own, and comes with the thread's page.
    const field = document.getElementById("composer")
    if (act === "attach" && to && to === here() && field?.querySelector("#composer-image-picker")) {
      window.dispatchEvent(new CustomEvent("ontic:attach", {detail: {thread: field.dataset.thread, files, chip: this.chip(), text: comment}}))
      return this.sent()
    }
    try {
      const form = new FormData()
      form.append("target", to)
      form.append("comment", comment)
      if (act === "send") {
        form.append("send", "true")
        form.append("id", this.page.id)
      }
      if (choice) form.append("choice", choice)
      form.append("chip", JSON.stringify(this.chip()))
      if (files[0]) {
        form.append("png", files[0])
        form.append("thumb", await thumbnail(files[0]))
      }
      const response = await fetch("/snaps", {method: "POST", headers: {"x-csrf-token": this.csrf()}, body: form})
      const {path, sent, error} = await response.json().catch(() => ({}))
      if (!response.ok) return this.tell("unsent", {why: typeof error === "string" && error.includes(" ") ? error : null})
      this.sent()
      if (sent) return this.pushEventTo(this.el, "sent", {to: sent})
      const link = document.getElementById("page-snap-go")
      link.setAttribute("href", path)
      link.click()
    } catch (_) { this.tell("unsent") }
  },
}
