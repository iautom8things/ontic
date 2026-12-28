import {nativeSnap} from "./page_snap.js"

// History shares unchanged strokes. Only the pointer preview is mutable.
const bounds = points => points.reduce(([l,t,r,b], [x,y]) =>
  [Math.min(l,x), Math.min(t,y), Math.max(r,x), Math.max(b,y)],
  [Infinity, Infinity, -Infinity, -Infinity])

function handles({tool, points}) {
  if (tool === "arrow") return points
  const [l,t,r,b] = bounds(points), x = (l+r)/2, y = (t+b)/2
  return [[l,t],[x,t],[r,t],[r,y],[r,b],[x,b],[l,b],[l,y]]
}

function transform({stroke, start, handle}, [x,y]) {
  const dx = x - start[0], dy = y - start[1]
  const {points, tool} = stroke
  if (handle < 0) return points.map(([a,b]) => [a+dx,b+dy])
  if (tool === "arrow") return points.map(([a,b], i) => i === handle ? [a+dx,b+dy] : [a,b])
  const grips = handles(stroke)
  const [ox,oy] = grips[(handle+4)%8], [hx,hy] = grips[handle]
  const sx = ox === hx ? 1 : 1 + dx/(hx-ox)
  const sy = oy === hy ? 1 : 1 + dy/(hy-oy)
  return points.map(([a,b]) => [ox+(a-ox)*sx,oy+(b-oy)*sy])
}

const read = name => getComputedStyle(document.documentElement).getPropertyValue(name).trim()
// What one attachment may hold (Ontic.Attachments): a PNG over this
// many bytes, or an edge over this many pixels, is drawn smaller.
const BYTES = 7000000, EDGE = 8000
const CANVAS_EDGE = 4096, CANVAS_PIXELS = 16_000_000

// Keep the working bitmap within WebKit's canvas limits, even before export.
function screenshot(image) {
  const {naturalWidth: w, naturalHeight: h} = image
  if (!w || !h) throw new Error("Missing image dimensions")
  const scale = Math.min(1, CANVAS_EDGE / Math.max(w, h), Math.sqrt(CANVAS_PIXELS / (w * h)))
  if (scale === 1) return image
  const small = document.createElement("canvas")
  small.width = Math.max(1, Math.floor(w * scale))
  small.height = Math.max(1, Math.floor(h * scale))
  small.getContext("2d").drawImage(image, 0, 0, small.width, small.height)
  return small
}

const blobOf = src => fetch(src).then(response => response.blob())

export const Annotator = {
  mounted() {
    this.canvas = this.el.querySelector("[data-annotate-canvas]")
    this.ctx = this.canvas.getContext("2d")
    this.open()
    this.file = this.el.querySelector("#annotator-file")
    this.file.addEventListener("change", () => {
      this.useScreenshot(this.file.files[0])
      this.file.value = ""
    })
    this.el.querySelector("#annotator-comment").addEventListener("input", () => {
      this.sync()
      clearTimeout(this.typed)
      this.typed = setTimeout(() => this.remember(), 250)
    })
    this.el.querySelector("#annotator-comment").addEventListener("keydown", e => {
      const send = this.el.querySelector("#annotator-send")
      if (e.key !== "Enter" || !(e.metaKey || e.ctrlKey) || e.isComposing) return
      e.preventDefault()
      if (!send.disabled) this.attach("send")
    })
    // Another thread's search holds the focus while the arrows light a row. Enter takes it.
    this.el.addEventListener("keydown", e => {
      if (e.target !== this.search || e.isComposing || e.keyCode === 229) return
      const by = {ArrowDown: 1, ArrowUp: -1}[e.key]
      if (by ? e.shiftKey || e.altKey || e.metaKey || e.ctrlKey : e.key !== "Enter") return
      e.preventDefault()
      // The Enter that chose Another thread can still be held down.
      if (this.sending || (!by && e.repeat)) return
      const q = this.search.value
      if (by) this.pushEventTo("#page-snap", "step", {q, by})
      else this.pushEventTo("#page-snap", "go", {q}, reply => { if (reply.picked) this.go(reply.words_only) })
    })
    if (!nativeSnap()) {
      this.el.querySelector("#annotator-import").hidden = false
      this.onPaste = e => {
        if (!this.el.closest("#annotator[data-state=open]")) return
        const data = e.clipboardData
        if (!data) return
        const image = Array.from(data.files || []).find(file => file.type.startsWith("image/")) ||
          Array.from(data.items || []).find(item => item.kind === "file" && item.type.startsWith("image/"))?.getAsFile()
        if (!image) return
        e.preventDefault()
        this.useScreenshot(image)
      }
      window.addEventListener("paste", this.onPaste)
    }
    const mac = /mac|iphone|ipad|ios/i.test(navigator.userAgentData?.platform || navigator.platform || "")
    this.onHistory = e => {
      const menu = e.type === "ontic:menu"
      if (menu && e.detail !== "undo" && e.detail !== "redo") return
      if (e.defaultPrevented || e.isComposing || e.altKey) return
      const path = e.composedPath?.() ?? [e.target]
      if (path.some(node => node.isContentEditable || node.matches?.("input, textarea, select"))) return
      if (!this.el.closest("#annotator[data-state=open]")) return
      // A busy drawing must not undo an unrelated text edit behind the drawer.
      if (menu) e.preventDefault()
      if (e.repeat || !this.editReady()) return
      if (menu) return this.history(e.detail === "redo")
      if (["Delete","Backspace"].includes(e.key) && this.selected >= 0) {
        e.preventDefault()
        return this.commit(this.strokes.filter((_, i) => i !== this.selected), -1)
      }
      if (e.key?.toLowerCase() !== "z" || (mac ? !e.metaKey || e.ctrlKey : !e.ctrlKey || e.metaKey)) return
      e.preventDefault()
      this.history(e.shiftKey)
    }
    window.addEventListener("ontic:menu", this.onHistory)
    window.addEventListener("keydown", this.onHistory)
    this.el.addEventListener("annotator:wait", () => this.state("wait"))
    this.el.addEventListener("annotator:failed", () => this.state("failed"))
    this.el.addEventListener("annotator:words", () => this.state("words"))
    this.el.addEventListener("annotator:image", e => this.load(e.detail.src, e.detail))
    this.el.addEventListener("annotator:earlier", () => { this.earlier.hidden = false })
    this.el.addEventListener("annotator:unsent", e => {
      this.el.querySelector("[data-annotate-why]").textContent = e.detail?.why || "It did not reach the thread. Try again."
      this.unsent(true)
      this.sending = false
      this.sync()
    })
    this.el.addEventListener("click", e => {
      if (this.capturing || this.live || this.sending) return
      const color = e.target.closest("#annotator-color [role=radio]")?.dataset.value
      if (color) {
        this.color = color
        this.light("annotator-color", color)
        const stroke = this.strokes[this.selected]
        if (this.shown === "ready" && stroke && stroke.color !== color)
          this.commit(this.strokes.map(s => s === stroke ? {...s, color} : s), this.selected)
        return
      }
      const tool = e.target.closest("#annotator-tool [role=radio]")
      if (tool) return this.pick(tool.dataset.value)
      const area = e.target.closest("#annotator-area [role=radio]")
      if (area) return this.area(area.dataset.value)
      const act = e.target.closest("[data-annotate]")?.dataset.annotate
      if (this.shown !== "ready" && (act === "undo" || act === "clear")) return
      if (act === "undo") this.history(false)
      else if (act === "clear" && this.strokes.length) this.commit([], -1)
      else if (act === "use") this.file?.click()
      else if (act === "camera") this.capture()
      else if (act === "cancel") this.close()
      else if (act === "retry") this.area(this.full ? "full" : "viewport", true)
      else if (act === "earlier") this.tell("earlier")
      else if (act === "part") this.tell("part", {comment: this.comment()})
      else if (act === "more") {
        const bar = this.el.querySelector("#annotator-bar"), more = !bar.toggleAttribute("data-less")
        this.el.querySelector("#annotator-more").setAttribute("aria-expanded", String(more))
      }
      else if (act === "attach" || act === "send") this.attach(act)
    })
    const at = e => {
      const r = this.canvas.getBoundingClientRect()
      return [(e.clientX - r.left) * this.canvas.width / r.width, (e.clientY - r.top) * this.canvas.height / r.height]
    }
    // One finger draws, so two scroll a picture taller than its stage.
    const fingers = this.fingers = new Map()
    const stage = this.el.querySelector("[data-annotate-stage]")
    this.canvas.addEventListener("pointerdown", e => {
      if (this.sending || this.capturing || !this.image || e.button !== 0) return
      e.preventDefault()
      this.canvas.focus({preventScroll: true})
      // Every finger is captured, so one lifted off the canvas still
      // ends here and the next single finger draws.
      this.canvas.setPointerCapture(e.pointerId)
      if (e.pointerType === "touch") fingers.set(e.pointerId, e.clientY)
      if (fingers.size > 1) {
        this.live = null
        this.syncMenu()
        return this.draw()
      }
      if (this.live) return
      const start = at(e)
      const active = this.strokes[this.selected]
      const radius = (e.pointerType === "touch" ? 16 : 9) * this.scale()
      const distance = ([x,y]) => Math.hypot(x-start[0],y-start[1])
      const grips = active ? handles(active) : []
      const nearest = Math.min(...grips.map(distance))
      const onGrip = nearest <= radius && nearest <= this.hitRadius(active, start, radius)
      const handle = onGrip ? grips.findIndex(p => distance(p) === nearest) : -1
      const index = handle >= 0 ? this.selected : this.hit(start, radius)
      this.select(index)
      const stroke = this.strokes[index]
      this.live = {id: e.pointerId, start, stroke, handle}
      this.syncMenu()
      this.draw()
    })
    this.canvas.addEventListener("pointermove", e => {
      if (fingers.size > 1 && fingers.has(e.pointerId)) {
        stage.scrollTop -= (e.clientY - fingers.get(e.pointerId)) / fingers.size
        fingers.set(e.pointerId, e.clientY)
      }
      if (this.live?.id !== e.pointerId) return
      const p = at(e), {stroke, start, preview} = this.live
      if (!preview && Math.hypot(p[0]-start[0],p[1]-start[1]) < 2 * this.scale()) return
      if (stroke) this.live.preview = {...stroke, points: transform(this.live, p)}
      else if (preview && this.tool === "pen") preview.points.push(p)
      else this.live.preview = {tool: this.tool, color: this.color, points: [start,p]}
      this.draw()
    })
    const end = e => {
      fingers.delete(e.pointerId)
      if (this.live?.id !== e.pointerId) return
      const {stroke, preview} = this.live
      this.live = null
      this.syncMenu()
      if (!preview || e.type !== "pointerup") return this.draw()
      if (stroke) this.commit(this.strokes.map(s => s === stroke ? preview : s), this.selected)
      else this.commit([...this.strokes, preview], -1)
    }
    this.canvas.addEventListener("lostpointercapture", end)
    this.canvas.addEventListener("pointerup", end)
    this.canvas.addEventListener("pointercancel", end)
  },
  destroyed() {
    this.releaseImport()
    clearTimeout(this.typed)
    window.removeEventListener("paste", this.onPaste)
    delete this.el.dataset.nativeEdit
    window.removeEventListener("ontic:menu", this.onHistory)
    window.removeEventListener("keydown", this.onHistory)
  },
  select(index) {
    this.selected = index
    if (index >= 0) this.color = this.strokes[index].color
    this.light("annotator-color", this.color)
  },
  reset() {
    this.live = null
    this.undo = []
    this.redo = []
    this.apply([], -1)
  },
  apply(strokes, index) {
    this.strokes = strokes
    this.select(index)
    this.sync()
    this.draw()
  },
  commit(strokes, index) {
    this.undo.push({strokes: this.strokes, index: this.selected})
    this.redo = []
    this.apply(strokes, index)
    this.remember()
  },
  // What they drew and wrote, for PageSnap to keep. A picture alone is not
  // worth keeping.
  remember() {
    clearTimeout(this.typed)
    const comment = this.comment(), {strokes, picture, imageFull} = this
    if (this.sending || !(strokes.length || comment || this.undo.length)) return
    this.tell("drawing", {picture, strokes, comment, full: !!imageFull})
  },
  history(redo) {
    const [from, to] = redo ? [this.redo, this.undo] : [this.undo, this.redo]
    if (!from.length) return
    to.push({strokes: this.strokes, index: this.selected})
    const {strokes, index} = from.pop()
    this.apply(strokes, index)
    this.remember()
  },
  releaseImport() {
    if (this.importUrl) URL.revokeObjectURL(this.importUrl)
    this.importUrl = null
  },
  async useScreenshot(file) {
    if (!file || this.sending || this.live || this.capturing || this.shown === "words") return
    const error = this.el.querySelector("#annotator-import-error")
    // WebKit reports 300 × 150 even for a zero-size SVG.
    if (file.type === "image/svg+xml" || /\.svgz?$/i.test(file.name)) {
      error.hidden = false
      return
    }
    const url = URL.createObjectURL(file)
    const part = this.part
    this.capturing = true
    try {
      const image = new Image()
      image.src = url
      await image.decode()
      if (!this.el.isConnected || part !== this.part) return
      const source = screenshot(image)
      this.releaseImport()
      if (source === image) this.importUrl = url
      this.pendingImage = null
      this.tell("captured")
      this.full = false
      this.light("annotator-area", "viewport")
      this.replaceImage(source, [], file)
    } catch {
      error.hidden = false
    } finally {
      if (this.importUrl !== url) URL.revokeObjectURL(url)
      this.capturing = false
    }
  },
  async capture() {
    if (this.shown !== "ready" || !nativeSnap()) return
    this.el.querySelector("#annotator-camera-error").hidden = true
    this.capturing = true
    this.syncMenu()
    const image = this.image
    try {
      this.draw(false)
      await new Promise(resolve => requestAnimationFrame(resolve))
      if (this.image !== image || !this.el.isConnected) return
      const png = await nativeSnap().postMessage({full: false, height: innerHeight})
      if (this.image !== image || !this.el.isConnected) return
      const snapshot = new Image()
      snapshot.src = "data:image/png;base64," + png
      await snapshot.decode()
      if (this.image !== image || !this.el.isConnected) return
      this.tell("captured")
      this.full = false
      this.light("annotator-area", "viewport")
      this.replaceImage(snapshot, [], await blobOf(snapshot.src))
    } catch {
      if (this.image !== image || !this.el.isConnected) return
      this.draw()
      this.el.querySelector("#annotator-camera-error").hidden = false
    } finally {
      this.capturing = false
      this.syncMenu()
    }
  },
  // A second Snap and draw while this is open starts over. A patch
  // redraws Attach with the server's disabled, so it is set again.
  updated() {
    if (this.el.dataset.part !== this.part) this.open()
    else this.sync()
    this.find()
  },
  // Another thread opens on its search, ready to type, and keeps the lit row in view.
  find() {
    const search = this.el.querySelector("#annotator-find-q")
    if (search && search !== this.search) {
      search.focus()
      search.select()
    }
    this.search = search
    const lit = search?.getAttribute("aria-activedescendant")
    if (lit && lit !== this.lit) document.getElementById(lit)?.scrollIntoView({block: "nearest"})
    this.lit = lit
  },
  // The thread is picked. What they wrote or drew goes at once. With neither, or while
  // the picture is still being taken, the comment is next. So it is when the picture
  // would not get there: the annotator says so, and Send is theirs to press.
  go(wordsOnly) {
    const ready = !this.el.querySelector("#annotator-send").disabled && !(wordsOnly && this.image)
    if (ready && (this.comment() || this.strokes.length)) this.attach("send")
    else this.el.querySelector("#annotator-comment").focus()
  },
  open() {
    this.releaseImport()
    this.pendingImage = null
    this.part = this.el.dataset.part
    this.image = this.live = this.picture = null
    this.earlier = this.el.querySelector("#annotator-earlier")
    this.earlier.hidden = true
    this.color = "annotate"
    this.camera = this.el.querySelector("#annotator-camera")
    this.camera.hidden = !nativeSnap()
    this.reset()
    this.title = this.el.dataset.title
    this.sending = false
    this.el.querySelector("#annotator-title").textContent = this.title
    this.el.querySelector("#annotator-comment").value = ""
    this.pick("pen")
    this.full = false
    this.light("annotator-area", "viewport")
    this.state("wait")
  },
  close() { this.js().exec(this.el.closest("#annotator").dataset.close) },
  tell(name, detail) { this.el.dispatchEvent(new CustomEvent("annotator:" + name, {bubbles: true, detail})) },
  comment() { return this.el.querySelector("#annotator-comment").value.trim() },
  state(name) {
    this.live = null
    this.shown = name
    this.el.querySelector("#annotator-import-error").hidden = true
    this.el.querySelector("#annotator-camera-error").hidden = true
    this.el.querySelector("[data-annotate-wait]").hidden = name !== "wait"
    this.el.querySelector("[data-annotate-failed]").hidden = name !== "failed"
    this.canvas.hidden = name !== "ready"
    this.el.querySelector("[data-annotate-hint]").hidden = name !== "ready"
    // A Viewport picture fits its stage whole; a full page keeps the
    // stage's width and scrolls.
    this.canvas.toggleAttribute("data-fit", !this.full)
    this.unsent(false)
    this.sync()
  },
  editReady() {
    return this.shown === "ready" && !this.sending && !this.live && !this.capturing
  },
  syncMenu() {
    if (!window.webkit?.messageHandlers?.onticMenu) return
    // An empty attribute keeps Edit with the busy drawer and disables both commands.
    this.el.dataset.nativeEdit = this.editReady()
      ? [this.undo.length && "undo", this.redo.length && "redo"].filter(Boolean).join(" ")
      : ""
  },
  // Attach waits for the picture. A picked part or their words say enough
  // without one, so they can still go when the snapshot failed.
  sync() {
    this.syncMenu()
    this.camera.disabled = this.shown !== "ready"
    this.el.querySelector("#annotator-undo").disabled = this.shown !== "ready" || !this.undo.length
    const bare = !this.image && (this.shown === "failed" && "about" in this.el.dataset || ["failed", "words"].includes(this.shown) && !!this.comment())
    const off = "sendOff" in this.el.dataset || this.sending || !(this.shown === "ready" || bare)
    for (const b of this.el.querySelectorAll("#annotator-attach, #annotator-send")) b.disabled = off
  },
  unsent(on) { this.el.querySelector("[data-annotate-unsent]")?.toggleAttribute("hidden", !on) },
  light(id, value) {
    for (const b of this.el.querySelectorAll(`#${id} [role=radio]`)) {
      b.setAttribute("aria-checked", String(b.dataset.value === value))
      b.dataset.state = b.dataset.value === value ? "lit" : "unlit"
    }
  },
  pick(tool) {
    this.select(-1)
    this.draw()
    this.tool = tool
    this.light("annotator-tool", tool)
  },
  area(value, retry = false) {
    this.full = value === "full"
    this.light("annotator-area", value)
    // Switching back after a failed capture recovers the last drawing.
    const restore = !retry && this.shown === "failed" && this.image && this.full === this.imageFull
    this.state(restore ? "ready" : "wait")
    if (restore) this.draw()
    this.tell("area", {full: this.full, restore: !!restore})
  },
  // A new picture starts with no strokes but the boxes or the drawing that
  // came with it, since the old ones lie in the old picture's pixels.
  async load(src, {boxes = [], strokes, full, current, finish} = {}) {
    const image = new Image()
    const picture = blobOf(src)
    this.pendingImage = image
    const active = () => this.pendingImage === image && this.el.isConnected && (!current || current())
    const failed = () => {
      if (active()) {
        this.pendingImage = null
        this.state("failed")
      }
      finish?.(false)
    }
    image.onerror = failed
    image.onload = async () => {
      if (!active()) return finish?.(false)
      try {
        const blob = await picture
        if (!active()) return finish?.(false)
        const source = screenshot(image)
        if (full !== undefined) {
          this.full = full
          this.light("annotator-area", full ? "full" : "viewport")
        }
        // Page picks use viewport units. Other boxes already use image pixels.
        const width = source.naturalWidth ?? source.width
        const height = source.naturalHeight ?? source.height
        const scaled = boxes.map(b => {
          const scale = b.of ? image.naturalWidth / b.of : 1
          const sx = scale * width / image.naturalWidth, sy = scale * height / image.naturalHeight
          return {x: b.x * sx, y: b.y * sy, w: b.w * sx, h: b.h * sy}
        })
        this.replaceImage(source, scaled, blob)
        if (strokes?.length) this.commit(strokes, -1)
      } catch {
        return failed()
      }
      this.pendingImage = null
      this.releaseImport()
      finish?.(true)
    }
    image.src = src
  },
  replaceImage(image, boxes, picture) {
    const {image: prior, imageFull, strokes, selected, undo, redo, picture: before} = this
    this.picture = picture
    const {width, height} = this.canvas
    try {
      this.drawImage(image, boxes)
    } catch (error) {
      Object.assign(this, {image: prior, picture: before, imageFull, strokes, selected, undo, redo})
      this.canvas.width = width
      this.canvas.height = height
      if (!this.canvas.hidden) this.draw()
      throw error
    }
  },
  drawImage(image, boxes) {
    this.image = image
    this.imageFull = this.full
    this.live = null
    this.redo = []
    this.undo = []
    this.strokes = []
    this.select(-1)
    this.canvas.width = image.naturalWidth ?? image.width
    this.canvas.height = image.naturalHeight ?? image.height
    for (const b of boxes) {
      const stroke = {tool: "box", color: this.color, points: [[b.x, b.y], [b.x + b.w, b.y + b.h]]}
      this.commit([...this.strokes, stroke], -1)
    }
    this.state("ready")
    this.draw()
    // A picked part further down opens in view.
    if (!boxes[0]) return
    const stage = this.el.querySelector("[data-annotate-stage]")
    const shown = this.canvas.getBoundingClientRect().height / this.canvas.height
    stage.scrollTop = (boxes[0].y + boxes[0].h / 2) * shown - stage.clientHeight / 2
  },
  scale() {
    return this.canvas.width / Math.max(1, this.canvas.getBoundingClientRect().width)
  },
  // Keep the full grab radius outside. Inside a small outline, leave
  // the middle half free for drawing, even under a selected handle.
  hitRadius(stroke, [x,y], radius) {
    this.path(stroke, 3 * this.scale())
    if (stroke.tool !== "box" && stroke.tool !== "circle") return radius
    if (!this.ctx.isPointInPath(x,y)) return radius
    const [l,t,r,b] = bounds(stroke.points)
    return Math.min(radius, (r-l)/4, (b-t)/4)
  },
  hit(point, radius) {
    const ctx = this.ctx, [x,y] = point
    return this.strokes.findLastIndex(s => {
      ctx.lineWidth = this.hitRadius(s, point, radius) * 2
      if (ctx.isPointInStroke(x,y)) return true
      if (s.tool !== "pen" || s !== this.strokes[this.selected]) return false
      const [l,t,r,b] = bounds(s.points)
      return x >= l && x <= r && y >= t && y <= b
    })
  },
  draw(editing = true) {
    if (!this.image) return
    const ctx = this.ctx, scale = this.scale(), width = 3 * scale
    ctx.clearRect(0, 0, this.canvas.width, this.canvas.height)
    ctx.drawImage(this.image, 0, 0)
    ctx.lineCap = "round"
    ctx.lineJoin = "round"
    const strokes = this.strokes.slice()
    if (this.live?.preview) strokes[this.selected < 0 ? strokes.length : this.selected] = this.live.preview
    const canvas = read("--o-canvas"), ink = read("--o-ink")
    for (const s of strokes) {
      this.path(s, width)
      ctx.lineWidth = width * 2.4
      ctx.strokeStyle = s.color === "canvas" ? ink : canvas
      ctx.stroke()
      ctx.lineWidth = width
      ctx.strokeStyle = read("--o-" + s.color)
      ctx.stroke()
    }
    const selected = strokes[this.selected]
    if (!editing || !selected) return
    ctx.save()
    ctx.lineWidth = 1.5 * scale
    ctx.strokeStyle = ink
    ctx.fillStyle = canvas
    if (selected.tool !== "arrow") {
      const [l,t,r,b] = bounds(selected.points)
      ctx.setLineDash([4*scale,4*scale])
      ctx.strokeRect(l,t,r-l,b-t)
      ctx.setLineDash([])
    }
    for (const [x,y] of handles(selected)) {
      ctx.beginPath()
      ctx.arc(x,y,4*scale,0,2*Math.PI)
      ctx.fill()
      ctx.stroke()
    }
    ctx.restore()
  },
  path({tool, points}, width) {
    const ctx = this.ctx
    const [a, b] = [points[0], points[points.length - 1]]
    if (!a || !b) return
    ctx.beginPath()
    if (tool === "pen") {
      ctx.moveTo(...a)
      for (const p of points) ctx.lineTo(...p)
    } else if (tool === "box") {
      ctx.rect(a[0], a[1], b[0] - a[0], b[1] - a[1])
    } else if (tool === "circle") {
      ctx.ellipse((a[0] + b[0]) / 2, (a[1] + b[1]) / 2, Math.abs(b[0] - a[0]) / 2, Math.abs(b[1] - a[1]) / 2, 0, 0, 2 * Math.PI)
    } else if (tool === "arrow") {
      const angle = Math.atan2(b[1] - a[1], b[0] - a[0])
      const head = width * 5
      ctx.moveTo(...a)
      ctx.lineTo(...b)
      for (const turn of [-0.5, 0.5]) {
        ctx.moveTo(...b)
        ctx.lineTo(b[0] - head * Math.cos(angle + turn), b[1] - head * Math.sin(angle + turn))
      }
    }
  },
  // The annotated picture as one PNG an attachment can hold.
  async blob(to) {
    // A linked machine takes the picture inside a message, which holds less.
    const most = to?.startsWith("peer:") ? 5000000 : BYTES
    const png = canvas => new Promise(done => canvas.toBlob(done, "image/png"))
    let scale = Math.min(1, EDGE / Math.max(this.canvas.width, this.canvas.height))
    let blob = scale === 1 ? await png(this.canvas) : null
    while (!blob || blob.size > most) {
      if (blob) scale *= Math.min(0.9, Math.sqrt(most / blob.size) * 0.95)
      const small = document.createElement("canvas")
      small.width = Math.max(1, Math.round(this.canvas.width * scale))
      small.height = Math.max(1, Math.round(this.canvas.height * scale))
      small.getContext("2d").drawImage(this.canvas, 0, 0, small.width, small.height)
      blob = await png(small)
      if (!blob) return null
    }
    return blob
  },
  async attach(act) {
    if (this.sending) return
    this.sending = true
    this.unsent(false)
    this.sync()
    // Where it goes is settled now, whatever they type in the search meanwhile.
    const {to, choice} = this.el.querySelector("#annotator-to").dataset
    const comment = this.comment()
    const name = `${this.title} snapshot.png`
    let files = []
    if (this.image) {
      this.draw(false)
      const blob = await this.blob(to)
      this.draw()
      if (!blob) { this.sending = false; return this.state("failed") }
      files = [new File([blob], name, {type: "image/png"})]
    }
    this.tell("attach", {files, comment, act, to, choice})
  },
}
