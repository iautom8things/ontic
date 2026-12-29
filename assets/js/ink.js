// Ink from an answer: the agent points at a part of the page while it talks, and the page
// draws a loop around that part (ontic.web.shell.req.ink). The ask window sends the parts of
// the row it is about, each with a name, and the answer links to one by it: [checks
// failing](#a22), which OnticWeb.Markdown writes as span.ontic-ink-a22. The ink lives as
// long as the answer does. It holds on to the part and not to a place on the screen, takes
// no click, and goes when its row goes.
import {boxIn, partsIn, rest} from "./framed_ink.js"

const NS = "http://www.w3.org/2000/svg", TAU = Math.PI * 2
const MOST = 3, WORDS = 4, STAYS = 5000, WIDE = 220, STROKE = 280
const calm = () => matchMedia("(prefers-reduced-motion: reduce)").matches
const phone = () => matchMedia("(max-width: 760px)").matches
const clamp = (n, low, high) => Math.min(high, Math.max(low, n))
// The scrolling page, or the panel over it in which the marked part stands (data-ink-field).
let field = null
const scroller = el => {
  for (let n = el; n && n !== document.body; n = n.parentElement) if (/auto|scroll/.test(getComputedStyle(n).overflowY)) return n
  return document.getElementById("main")
}
const main = () => field?.isConnected ? scroller(field) : document.getElementById("main")
const words = text => (text || "").replace(/\s+/g, " ").trim()
const shown = el => el.checkVisibility ? el.checkVisibility({checkVisibilityCSS: true, checkOpacity: true}) : el.getClientRects().length > 0
const overlap = (a, b) => Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left)) * Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top))
const gap = (a, b) => Math.hypot(Math.max(0, a.left - b.right, b.left - a.right), Math.max(0, a.top - b.bottom, b.top - a.bottom))
// What a piece of text says, whatever its numbers are now: "3 min ago" stays the same part.
const gist = el => words(el.textContent).replace(/\d+/g, "#")
const SMALL = new Set("a an and are at be by for has have in is it its of on still that the this to was were".split(" "))
const bare = text => words(text).toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(word => word && !SMALL.has(word)).map(word => word.replace(/s$/, ""))
const around = (r, x, y = x) => ({left: r.left - x, top: r.top - y, right: r.right + x, bottom: r.bottom + y})

// ---- The parts of a row

const names = new WeakMap(), parts = new Map()
let count = 0

// A part and the row it belongs to. A patch can put another record into the same element,
// so the row's id decides, and never the place on the page. Once the part says something else,
// the answer no longer speaks of it.
class Part {
  constructor(el, row) {
    this.el = el; this.row = row; this.id = row.id; this.gist = gist(el); this.path = []
    // An artifact's sheet leaves with its version, and with it what the answer pointed at.
    this.sheet = row.closest("[data-ink-field]")?.querySelector(".ink")
    for (let n = el; n !== row; n = n.parentElement) this.path.unshift([...n.parentElement.children].indexOf(n))
  }
  find() {
    if (this.sheet && !this.sheet.isConnected) return null
    if (this.el.isConnected && this.row.isConnected && this.row.id === this.id) return gist(this.el) === this.gist ? this.el : null
    const row = document.getElementById(this.id)
    let el = row
    for (const n of this.path) el = el?.children[n]
    if (!el || el.tagName !== this.el.tagName || gist(el) !== this.gist) return null
    this.row = row
    return this.el = el
  }
  // Where its words are. The element itself can be as wide as the row.
  box() {
    const el = this.find()
    if (!el || !shown(el)) return null
    const range = document.createRange()
    range.selectNodeContents(el)
    const rects = [...range.getClientRects()].filter(r => r.width > 1 && r.height > 1)
    if (!rects.length) return null
    const left = Math.min(...rects.map(r => r.left)), right = Math.max(...rects.map(r => r.right))
    const top = Math.min(...rects.map(r => r.top)), bottom = Math.max(...rects.map(r => r.bottom))
    return {left, top, right, bottom, width: right - left, height: bottom - top}
  }
}

// A part of a page in a frame, which says itself what it reads and where it stands.
class FramedPart {
  constructor(frame, n, text, row) {
    Object.assign(this, {el: frame, frame, n, text, row, framed: true})
    this.sheet = row.closest("[data-ink-field]")?.querySelector(".ink")
  }
  box() { return this.sheet && !this.sheet.isConnected ? null : shown(this.frame) ? boxIn(this.frame, this.n) : null }
}

// What goes along with a question about the row: its parts, or a promise of those of the page
// in its frame.
export function partsWith(row) {
  const frame = row.querySelector("iframe")
  if (!frame) return partsOf(row)
  const view = scroller(row).getBoundingClientRect(), at = frame.getBoundingClientRect()
  return partsIn(frame, Math.max(view.top, 0) - at.top, Math.min(view.bottom, innerHeight) - at.top).then(items => items.map(([n, text]) => {
    const name = "a" + ++count
    parts.set(name, new FramedPart(frame, n, text, row))
    return name + " " + text
  }).join("\n"))
}

// Each piece of text in the row under a name, one line each. What acts is left out: a button
// is no fact.
export function partsOf(row) {
  const lines = [], said = new Set()
  // Of something long, such as an artifact, only what they see goes along.
  const view = row.matches("[data-ink-view]") && scroller(row).getBoundingClientRect()
  for (const el of row.querySelectorAll("*")) {
    if (lines.length === 40) break
    if (view && !overlap(view, el.getBoundingClientRect())) continue
    if (el.closest("button, summary, .o-button, [role=button], [role=menu], [aria-hidden=true]") || !shown(el)) continue
    if (![...el.childNodes].some(n => n.nodeType === 3 && words(n.data).length > 2)) continue
    const text = words(el.textContent).slice(0, 160)
    if (said.has(text)) continue
    said.add(text)
    lines.push(named(el, row) + " " + text)
  }
  return lines.join("\n")
}

function named(el, row) {
  let name = names.get(el)
  if (!name || parts.get(name).gist !== gist(el)) { name = "a" + ++count; names.set(el, name) }
  parts.set(name, new Part(el, row))
  return name
}

// For a question about the whole page: the state of each of its rows under a name, with the
// row's number in the list that goes along. A row that is not drawn yet has none.
let listed = []
export function statesOf(ids) {
  listed = []
  ids.forEach((id, i) => {
    const row = document.getElementById(id), el = row && [...row.querySelectorAll("[data-ink-fact]")].find(shown)
    if (el) listed.push({name: named(el, row), id, line: i + 1})
  })
  return listed.map(row => row.name + " " + row.line).join("\n")
}

// ---- The pen

// The same mark is drawn the same way again, such as after a narrower window.
function dice(seed) {
  let n = seed % 2147483647 || 7
  return (low = 0, high = 1) => low + (high - low) * ((n = n * 16807 % 2147483647) / 2147483647)
}

const at = (points, fn) => points.map((p, i) => fn(p, i / (points.length - 1)))

// Once around and a little further, the end just outside the start.
function loop(w, h, roll) {
  const a = w / 2 + 5, b = h / 2 + 5, n = 3.8
  const from = roll(-2.5, -2.1), sweep = TAU + roll(.28, .5), one = roll(0, TAU), two = roll(0, TAU)
  const size = clamp(Math.min(a, b) * .06, 1.2, 3.2), steps = clamp(Math.round((a + b) / 3), 48, 260)
  return Array.from({length: steps + 1}, (_, i) => {
    const t = i / steps, angle = from + sweep * t, c = Math.cos(angle), s = Math.sin(angle)
    const out = 1 + (t - .5) * clamp(9 / b, .02, .16)
    const wave = size * (Math.sin(angle * 2 + one) * .6 + Math.sin(angle * 3 + two) * .4)
    const x = Math.sign(c) * Math.abs(c) ** (2 / n) * (a + wave), y = Math.sign(s) * Math.abs(s) ** (2 / n) * (b * out + wave)
    return [w / 2 + x, h / 2 + y]
  })
}

// What is too wide to go around gets a line below, and several lines a bracket at their left.
function beside(w, h, roll, lines) {
  const from = roll(-3, 0), to = w + roll(1, 4), lift = roll(.6, 1.6), one = roll(0, TAU)
  if (!lines) return Array.from({length: 41}, (_, i) => {
    const t = i / 40
    return [from + (to - from) * t, h + 4 - lift * Math.sin(t * Math.PI) + .5 * Math.sin(t * 9 + one)]
  })
  const corners = [[-4, -3], [-9, -2], [-10, h / 2], [-9, h + 2], [-4, h + 3]]
  return corners.slice(1).flatMap((b, i) => Array.from({length: 10}, (_, k) => [corners[i][0] + (b[0] - corners[i][0]) * k / 10, corners[i][1] + (b[1] - corners[i][1]) * k / 10])).concat([corners.at(-1)])
}

// A pen presses harder in the middle of a stroke and lifts at its end.
function press(points, roll, size = 3.6) {
  const one = roll(0, TAU)
  return at(points, (_, t) => size * (.8 + .2 * Math.sin(t * 7 + one)) * Math.min(1, .5 + t * 9) * Math.min(1, .32 + (1 - t) * 6))
}

const n1 = n => n.toFixed(1)
function smooth(p, closed) {
  let d = "M" + p[0].map(n1)
  for (let i = 1; i < p.length - 1; i++) d += "Q" + p[i].map(n1) + " " + n1((p[i][0] + p[i + 1][0]) / 2) + "," + n1((p[i][1] + p[i + 1][1]) / 2)
  return d + "L" + p.at(-1).map(n1) + (closed ? "Z" : "")
}

function shape(points, widths) {
  const left = [], right = []
  points.forEach(([x, y], i) => {
    const a = points[Math.max(0, i - 1)], b = points[Math.min(points.length - 1, i + 1)]
    const dx = b[0] - a[0], dy = b[1] - a[1], long = Math.hypot(dx, dy) || 1, half = widths[i] / 2
    left.push([x - dy / long * half, y + dx / long * half])
    right.unshift([x + dy / long * half, y - dx / long * half])
  })
  return smooth([...left, ...right], true)
}

const svg = (tag, attrs) => {
  const el = document.createElementNS(NS, tag)
  for (const [key, value] of Object.entries(attrs)) el.setAttribute(key, value)
  return el
}

let strokes = 0
// Ink on a halo of the page's own color. A mask with the same line runs ahead of it, so
// the stroke draws itself. Returns how long that takes.
function stroke(group, points, roll, wait, still) {
  const widths = press(points, roll), d = shape(points, widths), id = "ink-" + ++strokes
  const holder = svg("g", {}), line = svg("path", {d: smooth(points), fill: "none", stroke: "#fff", "stroke-width": 11, "stroke-linecap": "round", "stroke-linejoin": "round", pathLength: 1})
  holder.append(svg("path", {d, class: "ink-halo"}), svg("path", {d, class: "ink-line"}))
  group.append(holder)
  if (still) return 0
  const mask = svg("mask", {id, maskUnits: "userSpaceOnUse", x: -4000, y: -4000, width: 9000, height: 9000})
  mask.append(line)
  group.append(mask)
  holder.setAttribute("mask", "url(#" + id + ")")
  line.setAttribute("stroke-dasharray", "1 2")
  const run = line.animate([{strokeDashoffset: 1.02}, {strokeDashoffset: 0}], {duration: STROKE, delay: wait, easing: "cubic-bezier(.5, .1, .3, 1)", fill: "both"})
  run.finished.then(() => { holder.removeAttribute("mask"); mask.remove() }).catch(() => {})
  return STROKE
}

// ---- Where a label finds room

function taken() {
  const range = document.createRange(), field = main().getBoundingClientRect(), middle = field.left + field.width / 2
  // Where "1 above" and "1 below" can come.
  const rects = [ceiling(), floor() - 64].map(top => ({left: middle - 60, top, right: middle + 60, bottom: top + 64}))
  const walk = document.createTreeWalker(main(), NodeFilter.SHOW_TEXT)
  const near = r => r.width > 1 && r.bottom > 0 && r.top < innerHeight
  for (let n = walk.nextNode(), i = 0; n && i < 2500; n = walk.nextNode(), i++) {
    if (!n.data.trim() || n.parentElement.closest(".ink, script, style") || !near(n.parentElement.getBoundingClientRect()) || !shown(n.parentElement)) continue
    range.selectNodeContents(n)
    rects.push(...[...range.getClientRects()].filter(near))
  }
  for (const el of [...main().querySelectorAll("button, input, img, svg, canvas, [role=img]"), ...document.querySelectorAll("[data-band], [data-ink-answer]")]) {
    const r = (el.matches("[data-ink-answer]") ? el.closest(".o-sheet") || el : el).getBoundingClientRect()
    if (near(r) && (r.width * r.height < 30000 || el.matches("[data-band], [data-ink-answer]"))) rects.push(r)
  }
  return rects
}

// Words nearer to another mark than to their own read as that one's.
const strays = (r, ring, rings) => rings.some(q => gap(r, q) < gap(r, ring) * 2 + 24)

// Beside the part and inside its own row, so it never reads as another row's. It covers no
// text and nothing that acts: without room there is no label, since the answer says the words.
function room(ring, w, h, row, full, rings) {
  const field = main().getBoundingClientRect(), reach = 170
  const left = Math.max(field.left, row.left) + 8, right = Math.min(innerWidth, field.right, row.right) - 8 - w
  let best = null, least = Infinity
  for (let y = ring.top - 70 - h; y <= ring.bottom + 70; y += 6)
    for (let x = Math.max(left, ring.left - reach - w); x <= Math.min(right, ring.right + reach); x += 12) {
      const r = {left: x, top: y, right: x + w, bottom: y + h}, air = around(r, 5, 2)
      if (r.top < row.top || r.bottom > row.bottom || overlap(air, ring) || full.some(q => overlap(air, q)) || strays(r, ring, rings)) continue
      const cost = gap(r, ring) * 3 + Math.abs(y + h / 2 - (ring.top + ring.bottom) / 2)
      if (cost < least) { least = cost; best = r }
    }
  return best
}

// ---- Marks

const marks = new Map()
let tick = 0, fades = 0, tries = 0, frames = 0

// The ink of the page stands inside #main, so it scrolls with its row and the page's header
// covers it.
const sheet = () => (field?.isConnected && field.querySelector(".ink")) || document.getElementById("ink")

// What the part stands on, so the halo and the label's ground are of the same color.
function ground(el) {
  for (let n = el; n; n = n.parentElement) {
    const color = getComputedStyle(n).backgroundColor
    if (!/^transparent$|[,/] ?0\)$/.test(color)) return color
  }
  return ""
}

class Mark {
  constructor(name, part, text) {
    Object.assign(this, {name, part, seed: Number(name.slice(1)) * 7919 + 11})
    if (!sheet().querySelector("svg")) sheet().append(svg("svg", {"aria-hidden": "true"}))
    this.group = svg("g", {})
    this.ground = ground(part.el)
    this.group.style.setProperty("--ink-ground", this.ground)
    sheet().querySelector("svg").append(this.group)
    this.text = words(text).split(" ").slice(0, WORDS).join(" ")
  }
  // Draws it for the size its part has now.
  draw(box, wait, still) {
    const roll = dice(this.seed)
    this.size = [box.width, box.height, innerWidth]
    this.group.replaceChildren()
    const lines = box.height > 34, wide = box.width > WIDE
    const ms = stroke(this.group, wide || lines ? beside(box.width, box.height, roll, lines) : loop(box.width, box.height, roll), roll, wait, still)
    this.write(box, wait + ms, still)
    return ms
  }
  write(box, wait, still) {
    this.label?.remove()
    this.label = null
    // What else stands in a frame is not known here, so no label can cover it.
    if (this.part.framed) return
    // The row says it already, or the label only says the marked words again.
    const said = bare(this.part.el.textContent), says = bare(this.text), whole = bare(this.part.row.textContent)
    if (says.every(word => whole.includes(word)) || said.every(word => says.includes(word))) return
    this.label = document.createElement("p")
    this.label.textContent = this.text
    this.label.style.backgroundColor = this.ground
    // The answer says it, so a screen reader hears it once.
    this.label.setAttribute("aria-hidden", "true")
    sheet().append(this.label)
    const others = [...marks.values()].filter(m => m !== this).map(m => m.places())
    const row = this.part.row.getBoundingClientRect()
    const spot = room(around(box, 10, 8), this.label.offsetWidth, this.label.offsetHeight, row, [...taken(), ...others.flat()], others.map(at => at[0]).filter(Boolean))
    if (!spot) { this.label.remove(); return this.label = null }
    this.off = [spot.left - box.left, spot.top - box.top]
    if (!still) this.label.animate([{clipPath: "inset(-20px 100% -20px -20px)"}, {clipPath: "inset(-20px)"}], {duration: clamp(this.text.length * 14, 120, 300), delay: wait, fill: "backwards"})
  }
  // Where its line and its label stand now.
  places() {
    const box = this.part.box()
    return [box && around(box, 10, 8), this.label?.getBoundingClientRect()].filter(Boolean)
  }
  // False once its row is gone.
  follow() {
    const box = this.part.box()
    if (!box) return false
    if (Math.abs(box.width - this.size[0]) > 1 || Math.abs(box.height - this.size[1]) > 1 || this.size[2] !== innerWidth) this.draw(box, 0, true)
    const base = sheet().getBoundingClientRect()
    this.past = box.top > floor() - 8 ? 1 : box.bottom < ceiling() + 8 ? -1 : 0
    const place = (box.left - base.left).toFixed(1) + "px " + (box.top - base.top).toFixed(1) + "px"
    if (this.place !== place) this.group.style.translate = this.place = place
    if (this.label) this.label.style.translate = (box.left - base.left + this.off[0]).toFixed(1) + "px " + (box.top - base.top + this.off[1]).toFixed(1) + "px"
    return true
  }
  end(ms) {
    marks.delete(this.name)
    tell()
    for (const el of [this.group, this.label].filter(Boolean)) {
      if (calm() || !ms) el.remove()
      else el.animate([{opacity: 1}, {opacity: 0}], {duration: ms, fill: "forwards"}).finished.then(() => el.remove(), () => el.remove())
    }
  }
}

// The lowest place in sight. The phone's window lies over the page below it.
function floor() {
  const over = phone() && document.querySelector("[data-ink-answer]")?.closest(".o-sheet")?.getBoundingClientRect()
  const docks = field?.isConnected ? [] : [...document.querySelectorAll("[data-band=bottom]")].filter(shown).map(el => el.getBoundingClientRect().top)
  return Math.min(main().getBoundingClientRect().bottom, innerHeight, over ? over.top : innerHeight, ...docks)
}

// The highest place in sight, below the phone's header.
function ceiling() {
  const heads = field?.isConnected ? [] : [...document.querySelectorAll("#main .layer-header, [data-band=top]")].filter(shown).map(el => el.getBoundingClientRect().bottom)
  return Math.max(main().getBoundingClientRect().top, ...heads)
}

function follow() {
  tick = 0
  for (const mark of marks.values()) if (!mark.follow()) mark.end(150)
  if (frames++ % 6 === 0 || !marks.size) beyond()
  if (marks.size) tick = requestAnimationFrame(follow)
  else quiet()
}

// The phone's window covers the end of a short panel, so the panel gets room to scroll there
// for as long as the window is open.
let stretched = null
function stretch(by) {
  const lack = field?.isConnected ? by - (main().scrollHeight - main().clientHeight - main().scrollTop) : 0
  if (lack <= 0) return
  stretched = field
  held(field, ["style"])
  field.style.paddingBottom = parseFloat(getComputedStyle(field).paddingBottom) + lack + "px"
}
function relax() {
  stretched?.style.removeProperty("padding-bottom")
  stretched = null
}

// Ink out of sight says where it is. Only the owner scrolls. The window and the drawers
// stay open for a tap on it (`keep` of their sheets).
function beyond() {
  for (const way of [1, -1]) {
    const far = [...marks.values()].filter(m => m.past === way), id = way > 0 ? "ink-below" : "ink-above"
    let more = document.getElementById(id)
    if (!far.length) { more?.remove(); continue }
    if (!more) {
      more = Object.assign(document.createElement("button"), {id, type: "button", className: "ink-more layer-toast"})
      more.addEventListener("click", () => {
        const [next] = [...marks.values()].filter(m => m.past === way).sort((a, b) => way * (a.places()[0].top - b.places()[0].top))
        const at = next?.places()[0]
        clearTimeout(fades)
        fades = setTimeout(fade, STAYS)
        if (!at) return
        const by = (at.top + at.bottom - ceiling() - floor()) / 2
        stretch(by)
        main().scrollBy({top: by, behavior: calm() ? "auto" : "smooth"})
      })
      document.body.append(more)
    }
    more.textContent = far.length + (way > 0 ? " below" : " above")
    const field = main().getBoundingClientRect()
    more.style[way > 0 ? "bottom" : "top"] = 14 + (way > 0 ? innerHeight - floor() : ceiling()) + "px"
    // In the middle, or beside a mark that stands there.
    const inks = [...marks.values()].filter(m => !m.past).flatMap(m => m.places())
    for (const at of [more.at || .5, .5, .8, .2]) {
      more.at = at
      more.style.left = field.left + field.width * at + "px"
      if (!inks.some(r => overlap(more.getBoundingClientRect(), r))) break
    }
  }
}

// The window says whether marks stand, for its Clear button.
let host = null
const tell = () => host?.toggleAttribute("data-marks", marks.size > 0)

function mark(name, text, wait = 0) {
  const part = parts.get(name), box = part?.box()
  if (box) field = part.row.closest("[data-ink-field]")
  if (!box || !sheet() || (!marks.has(name) && marks.size >= MOST)) return 0
  marks.get(name)?.end(0)
  const made = new Mark(name, part, text)
  marks.set(name, made)
  tell()
  const ms = made.draw(box, calm() ? 0 : wait, calm())
  made.follow()
  // The words of an earlier mark can stand by this one now.
  const [ring] = made.places()
  for (const other of marks.values()) {
    const at = other !== made && other.label && other.part.box()
    if (at && strays(other.places()[1], other.places()[0], [ring])) { other.write(at, 0, true); other.follow() }
  }
  tick ||= requestAnimationFrame(follow)
  return ms + 90
}

const quiet = () => { for (const part of parts.values()) if (part.framed) rest(part.frame) }
const clear = ms => { for (const one of [...marks.values()]) one.end(ms); dim([]); quiet() }

// The rows an answer about the page leaves out step back while its ink stands. A style sheet
// does it, since a patch writes the classes of a row again.
const dimmer = document.createElement("style")
let dimmed = ""
function dim(ids) {
  const rows = ids.map(id => "#" + CSS.escape(id)).join()
  if (rows === dimmed) return
  const all = [dimmed, rows].filter(Boolean).join()
  dimmed = rows
  dimmer.isConnected || document.head.append(dimmer)
  dimmer.textContent = (calm() ? "" : all + " { transition: opacity .25s }\n") + (rows && rows + " { opacity: .4 }")
}

// Nobody misses ink that ended while they were in another window.
function fade() {
  if (document.hidden) return void (fades = setTimeout(fade, STAYS))
  clear(900)
}

// ---- The answer

const INK = "[data-ink-answer] [class^=ontic-ink-]"
const nameOf = el => el.className.replace("ontic-ink-", "")
let drawn = new Set()

// It arrives in patches, and each writes its words again, so what was drawn is kept here. An
// asked worker runs while it answers, and its row says "Idle" again only after that, so a part
// that is not there now is tried a few times more.
function answered(more = 8) {
  clearTimeout(tries)
  const answer = document.querySelector("[data-ink-answer]")
  if (!answer) relax()
  if (!answer) { if (drawn.size) { drawn = new Set(); clear(200) } return }
  let wait = 0, missing = false
  for (const el of answer.querySelectorAll("[class^=ontic-ink-]")) {
    const name = nameOf(el)
    if (drawn.has(name) || drawn.size >= MOST) continue
    const ms = mark(name, el.textContent, wait)
    if (ms) drawn.add(name)
    else missing = true
    wait += ms
  }
  // They move while the answer grows, and then the window can cover one.
  if (marks.size) aside(answer.closest(".o-sheet"))
  if (marks.size) low(answer.closest(".o-sheet"))
  // A page in a frame tells where its part stands only once it is asked.
  if (missing && more) tries = setTimeout(answered, more === 8 ? 120 : 500, more - 1)
  clearTimeout(fades)
  // The agent can look something up in the middle of its answer.
  if (["working", "waiting"].includes(answer.closest("[data-state]")?.dataset.state)) return
  fades = setTimeout(fade, STAYS)
  const linked = new Set([...answer.querySelectorAll("[class^=ontic-ink-]")].map(nameOf))
  if (marks.size && listed.some(row => linked.has(row.name))) dim(listed.filter(row => !linked.has(row.name)).map(row => row.id))
}

export const Ink = {
  mounted() {
    this.seen = new MutationObserver(() => answered())
    this.seen.observe(this.el, {childList: true, subtree: true, characterData: true, attributeFilter: ["data-state"]})
    // A hover or a tap on the words draws it again.
    this.again = e => {
      if (e.type === "click" && e.target.closest?.("[data-ink-clear]")) return clearTimeout(tries), clear(150)
      const el = e.target.closest?.(INK)
      if (!el || (e.type === "pointerover" && e.pointerType !== "mouse")) return
      const again = () => mark(nameOf(el), el.textContent)
      if (!again() && parts.get(nameOf(el))?.framed) setTimeout(again, 120)
      clearTimeout(fades)
      fades = setTimeout(fade, STAYS)
    }
    for (const type of ["pointerover", "click"]) this.el.addEventListener(type, this.again)
    held = (el, names) => this.js().ignoreAttributes(el, names)
    host = this.el
    held(host, ["data-marks"])
  },
  destroyed() { this.seen.disconnect(); clearTimeout(fades); clearTimeout(tries); clear(0); drawn = new Set(); beyond(); relax() },
}

// With marks on several rows the window can stand over one. Then it steps aside, and only
// then. It says so with data-held, so .Overlay leaves its place alone.
let held = () => {}
function aside(el) {
  if (!el || phone() || getComputedStyle(el).position !== "absolute") return
  const now = el.getBoundingClientRect(), {width: w, height: h} = now
  const inks = [...marks.values()].filter(m => !m.past).flatMap(m => m.places())
  const over = r => inks.reduce((sum, q) => sum + overlap(r, q), 0)
  if (over(now) < 1) return
  // Over a panel it can stand on the page beside it.
  const from = field?.isConnected ? 0 : main().getBoundingClientRect().left
  let best = null, least = Infinity
  // Room below for the words that still come.
  for (let y = 12; y <= innerHeight - Math.max(h, 280) - 12; y += 16)
    for (let x = from + 12; x <= innerWidth - w - 12; x += 32) {
      const r = {left: x, top: y, right: x + w, bottom: y + h}, cost = over(r) * 40 + Math.hypot(x - now.left, y - now.top)
      if (cost < least) { least = cost; best = r }
    }
  if (!best || over(best) > over(now) * .7) return
  const host = el.offsetParent.getBoundingClientRect()
  el.dataset.held = ""
  Object.assign(el.style, {left: best.left - host.left + "px", top: best.top - host.top + "px", right: "auto", maxHeight: innerHeight - best.top - 12 + "px", overflowY: "auto"})
  held(el, ["style", "data-held"])
  if (!calm()) el.animate([{translate: now.left - best.left + "px " + (now.top - best.top) + "px"}, {translate: "0 0"}], {duration: 260, easing: "cubic-bezier(.2, .7, .2, 1)"})
}

// The phone's window starts low beside marks, so a marked row stands above it. A drag at its
// bar takes it up (.Overlay).
function low(el) {
  if (!phone() || !el || el.dataset.rise) return
  el.dataset.rise = "low"
  held(el, ["data-rise"])
}
