// Ink from an answer: the agent points at a part of the page while it talks, and the page
// draws a loop around that part (ontic.web.shell.req.ink). The ask window sends the parts of
// the row it is about, each with a name, and the answer links to one by it: [checks
// failing](#a22), which OnticWeb.Markdown writes as span.ontic-ink-a22. The ink lives as
// long as the answer does. It holds on to the part and not to a place on the screen, takes
// no click, and goes when its row goes.
const NS = "http://www.w3.org/2000/svg", TAU = Math.PI * 2
const MOST = 3, WORDS = 4, STAYS = 5000, WIDE = 220, STROKE = 280
const calm = () => matchMedia("(prefers-reduced-motion: reduce)").matches
const phone = () => matchMedia("(max-width: 760px)").matches
const clamp = (n, low, high) => Math.min(high, Math.max(low, n))
const main = () => document.getElementById("main")
const words = text => (text || "").replace(/\s+/g, " ").trim()
const shown = el => el.checkVisibility ? el.checkVisibility({checkVisibilityCSS: true, checkOpacity: true}) : el.getClientRects().length > 0
const overlap = (a, b) => Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left)) * Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top))
const gap = (a, b) => Math.hypot(Math.max(0, a.left - b.right, b.left - a.right), Math.max(0, a.top - b.bottom, b.top - a.bottom))
// What a piece of text says, whatever its numbers are now: "3 min ago" stays the same part.
const gist = el => words(el.textContent).replace(/\d+/g, "#")
const SMALL = new Set("a an and are at be by for has have in is it its of on still that the this to was were".split(" "))
const bare = text => words(text).toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(word => word && !SMALL.has(word))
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
    for (let n = el; n !== row; n = n.parentElement) this.path.unshift([...n.parentElement.children].indexOf(n))
  }
  find() {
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

// Each piece of text in the row under a name, one line each. What acts is left out: a button
// is no fact.
export function partsOf(row) {
  const lines = [], said = new Set()
  for (const el of row.querySelectorAll("*")) {
    if (lines.length === 40) break
    if (el.closest("button, summary, .o-button, [role=button], [role=menu], [aria-hidden=true]") || !shown(el)) continue
    if (![...el.childNodes].some(n => n.nodeType === 3 && words(n.data).length > 2)) continue
    const text = words(el.textContent).slice(0, 160)
    if (said.has(text)) continue
    said.add(text)
    let name = names.get(el)
    if (!name || parts.get(name).gist !== gist(el)) { name = "a" + ++count; names.set(el, name) }
    parts.set(name, new Part(el, row))
    lines.push(name + " " + text)
  }
  return lines.join("\n")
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
  const rects = [], range = document.createRange()
  const walk = document.createTreeWalker(main(), NodeFilter.SHOW_TEXT)
  const near = r => r.width > 1 && r.bottom > 0 && r.top < innerHeight
  for (let n = walk.nextNode(), i = 0; n && i < 2500; n = walk.nextNode(), i++) {
    if (!n.data.trim() || n.parentElement.closest(".ink, script, style") || !near(n.parentElement.getBoundingClientRect()) || !shown(n.parentElement)) continue
    range.selectNodeContents(n)
    rects.push(...[...range.getClientRects()].filter(near))
  }
  for (const el of document.querySelectorAll("#main :is(button, input, img, svg, canvas, [role=img]), [data-band], [data-ink-answer]")) {
    const r = (el.matches("[data-ink-answer]") ? el.closest(".o-sheet") || el : el).getBoundingClientRect()
    if (near(r) && (r.width * r.height < 30000 || el.matches("[data-band], [data-ink-answer]"))) rects.push(r)
  }
  return rects
}

// Beside the part, in its own row when that has room. It covers no text and nothing that
// acts: without room there is no label, since the answer says the words already.
function room(ring, w, h, row, full) {
  const field = main().getBoundingClientRect(), reach = 170
  const left = Math.max(field.left, row.left) + 8, right = Math.min(innerWidth, field.right, row.right) - 8 - w
  let best = null, least = Infinity
  for (let y = ring.top - 70 - h; y <= ring.bottom + 70; y += 6)
    for (let x = Math.max(left, ring.left - reach - w); x <= Math.min(right, ring.right + reach); x += 12) {
      const r = {left: x, top: y, right: x + w, bottom: y + h}, air = around(r, 5, 2)
      if (overlap(air, ring) || full.some(q => overlap(air, q))) continue
      const inside = r.top >= row.top && r.bottom <= row.bottom
      const cost = gap(r, ring) * 3 + Math.abs(y + h / 2 - (ring.top + ring.bottom) / 2) + (inside ? 0 : 160)
      if (cost < least) { least = cost; best = r }
    }
  return best
}

// ---- Marks

const marks = new Map()
let tick = 0, fades = 0, tries = 0, frames = 0

// The ink of the page stands inside #main, so it scrolls with its row and the page's header
// covers it.
const sheet = () => document.getElementById("ink")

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
    if (!sheet().firstChild) sheet().append(svg("svg", {"aria-hidden": "true"}))
    this.group = svg("g", {})
    this.ground = ground(part.el)
    this.group.style.setProperty("--ink-ground", this.ground)
    sheet().firstChild.append(this.group)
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
    // The page says it already, or the label only says the marked words again.
    const said = bare(this.part.el.textContent), says = bare(this.text)
    if (says.every(word => said.includes(word)) || said.every(word => says.includes(word))) return
    this.label = document.createElement("p")
    this.label.textContent = this.text
    this.label.style.backgroundColor = this.ground
    // The answer says it, so a screen reader hears it once.
    this.label.setAttribute("aria-hidden", "true")
    sheet().append(this.label)
    const others = [...marks.values()].filter(m => m !== this).flatMap(m => m.places())
    const row = this.part.row.getBoundingClientRect()
    const spot = room(around(box, 10, 8), this.label.offsetWidth, this.label.offsetHeight, row, [...taken(), ...others])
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
    for (const el of [this.group, this.label].filter(Boolean)) {
      if (calm() || !ms) el.remove()
      else el.animate([{opacity: 1}, {opacity: 0}], {duration: ms, fill: "forwards"}).finished.then(() => el.remove(), () => el.remove())
    }
  }
}

// The lowest place in sight. The phone's window lies over the page below it.
function floor() {
  const over = phone() && document.querySelector("[data-ink-answer]")?.closest(".o-sheet")?.getBoundingClientRect()
  const docks = [...document.querySelectorAll("[data-band=bottom]")].filter(shown).map(el => el.getBoundingClientRect().top)
  return Math.min(main().getBoundingClientRect().bottom, innerHeight, over ? over.top : innerHeight, ...docks)
}

// The highest place in sight, below the phone's header.
function ceiling() {
  const heads = [...document.querySelectorAll("#main .layer-header, [data-band=top]")].filter(shown).map(el => el.getBoundingClientRect().bottom)
  return Math.max(main().getBoundingClientRect().top, ...heads)
}

function follow() {
  tick = 0
  for (const mark of marks.values()) if (!mark.follow()) mark.end(150)
  if (frames++ % 6 === 0 || !marks.size) beyond()
  if (marks.size) tick = requestAnimationFrame(follow)
}

// Ink out of sight says where it is. Only the owner scrolls.
function beyond() {
  for (const way of [1, -1]) {
    const far = [...marks.values()].filter(m => m.past === way), id = way > 0 ? "ink-below" : "ink-above"
    let more = document.getElementById(id)
    if (!far.length) { more?.remove(); continue }
    if (!more) {
      more = Object.assign(document.createElement("button"), {id, type: "button", className: "ink-more layer-toast"})
      // The window stays open for a tap here (.Overlay).
      more.dataset.keep = ""
      more.addEventListener("click", () => {
        const [next] = [...marks.values()].filter(m => m.past === way).sort((a, b) => way * (a.places()[0].top - b.places()[0].top))
        next?.part.find()?.scrollIntoView({block: "center", behavior: calm() ? "auto" : "smooth"})
      })
      document.body.append(more)
    }
    more.textContent = far.length + (way > 0 ? " below" : " above")
    const field = main().getBoundingClientRect()
    more.style.left = field.left + field.width / 2 + "px"
    more.style[way > 0 ? "bottom" : "top"] = 14 + (way > 0 ? innerHeight - floor() : ceiling()) + "px"
  }
}

function mark(name, text, wait = 0) {
  const part = parts.get(name), box = part?.box()
  if (!box || !sheet() || (!marks.has(name) && marks.size >= MOST)) return 0
  marks.get(name)?.end(0)
  const made = new Mark(name, part, text)
  marks.set(name, made)
  const ms = made.draw(box, calm() ? 0 : wait, calm())
  made.follow()
  tick ||= requestAnimationFrame(follow)
  return ms + 90
}

const clear = ms => { for (const one of [...marks.values()]) one.end(ms) }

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
  if (missing && more) tries = setTimeout(answered, 500, more - 1)
  clearTimeout(fades)
  // The agent can look something up in the middle of its answer.
  if (!["working", "waiting"].includes(answer.closest("[data-state]")?.dataset.state)) fades = setTimeout(fade, STAYS)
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
      mark(nameOf(el), el.textContent)
      clearTimeout(fades)
      fades = setTimeout(fade, STAYS)
    }
    for (const type of ["pointerover", "click"]) this.el.addEventListener(type, this.again)
  },
  destroyed() { this.seen.disconnect(); clearTimeout(fades); clearTimeout(tries); clear(0); drawn = new Set(); beyond() },
}
