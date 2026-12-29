// The review bridge inside a widget's frame. It takes one hello from the
// frame's parent, with a private port and a nonce, and from then on talks
// only over that port: it sets the theme and the Look the parent sends,
// reports the body's height, and runs the picker. The widget's own scripts
// share this document, so the parent treats every message as untrusted.
// In a capture (data-ontic-snap) it posts the height to the capture's page
// once fonts are ready. The hover ring and its tag draw in the seed-only
// --o-safe-* tokens the document always carries: a dark ring between two
// light halos in light, the reverse in dark, so it reads on any colors.
const root = document.documentElement
let port = null, nonce = null, last = 0, queued = false, stop = null, typed = false
const send = m => port?.postMessage({...m, nonce})
const theme = t => { if (t === "light" || t === "dark") { root.dataset.theme = t; root.style.colorScheme = t } }
const box = document.createElement("div")
box.setAttribute("aria-hidden", "true")
box.style.cssText = "position:fixed;display:none;pointer-events:none;box-sizing:border-box;outline:2px solid var(--o-safe-ink);outline-offset:2px;box-shadow:0 0 0 2px var(--o-safe-canvas),0 0 0 6px var(--o-safe-canvas);z-index:2147483647"
const label = document.createElement("span")
label.style.cssText = "position:absolute;left:-1px;max-width:min(320px,90vw);overflow:hidden;text-overflow:ellipsis;white-space:nowrap;padding:2px 6px;font:600 12px/18px system-ui,sans-serif;background:var(--o-safe-ink);color:var(--o-safe-canvas)"
box.append(label)
const height = () => {
  const b = document.body, s = getComputedStyle(b)
  return Math.ceil(b.getBoundingClientRect().height + parseFloat(s.marginTop) + parseFloat(s.marginBottom))
}
const report = () => {
  const h = height()
  if (Math.abs(h - last) > 1) { last = h; send({type: "height", value: h}) }
}
const measure = () => {
  if (queued) return
  queued = true
  requestAnimationFrame(() => {
    queued = false
    report()
  })
}
// The ink of an answer (assets/js/framed_ink.js). The pieces of text between two heights each get
// a number, and the parent asks where some of them stand. It is told again when that changes.
const numbers = new WeakMap(), pieces = new Map()
const words = el => el.textContent.replace(/\s+/g, " ").trim()
const gist = el => words(el).replace(/\d+/g, "#")
let watched = [], told = "", looking = 0
const parts = (top, bottom) => {
  const items = [], said = new Set()
  for (const el of document.body.querySelectorAll("*")) {
    if (items.length === 40) break
    if (![...el.childNodes].some(n => n.nodeType === 3 && n.data.trim().length > 2)) continue
    if (el.closest("script, style, noscript, template, [aria-hidden=true]") || el.checkVisibility?.({checkVisibilityCSS: true, checkOpacity: true}) === false) continue
    const r = el.getBoundingClientRect(), text = words(el).slice(0, 160)
    if (r.width < 2 || r.height < 2 || r.bottom <= top || r.top >= bottom || said.has(text)) continue
    said.add(text)
    let n = numbers.get(el)
    if (!n || pieces.get(n).gist !== gist(el)) { n = pieces.size + 1; numbers.set(el, n); pieces.set(n, {el, gist: gist(el)}) }
    items.push([n, text])
  }
  return items
}
const place = n => {
  const piece = pieces.get(n)
  if (!piece?.el.isConnected || gist(piece.el) !== piece.gist) return null
  const range = document.createRange()
  range.selectNodeContents(piece.el)
  const rects = [...range.getClientRects()].filter(r => r.width > 1 && r.height > 1)
  if (!rects.length) return null
  return [Math.min(...rects.map(r => r.left)), Math.min(...rects.map(r => r.top)), Math.max(...rects.map(r => r.right)), Math.max(...rects.map(r => r.bottom))].map(Math.round)
}
const look = () => {
  cancelAnimationFrame(looking)
  if (!watched.length) return
  const boxes = watched.map(n => [n, place(n)]), now = JSON.stringify(boxes)
  if (now !== told) { told = now; send({type: "boxes", boxes}) }
  looking = requestAnimationFrame(look)
}
const commands = {
  parts: d => send({type: "parts", items: parts(d.top, d.bottom)}),
  watch: d => { watched = d.parts; told = ""; look() },
  theme: d => theme(d.value),
  look: d => { const s = document.getElementById("ontic-look"); if (s && typeof d.css === "string") s.textContent = d.css },
  pick: d => {
    stop?.()
    stop = d.on ? picker(document, {box, label, skip: el => el === box || el === label || el === root || el === document.body,
      onPick: p => { stop = null; send(p ? {type: "pick", ...p, theme: root.dataset.theme} : {type: "pick_cancel"}) }}) : null
  },
}
addEventListener("message", e => {
  if (port || e.source !== parent || e.data?.type !== "ontic:hello" || !e.ports[0]) return
  nonce = String(e.data.nonce).slice(0, 64)
  port = e.ports[0]
  port.onmessage = ({data}) => commands[data?.type]?.(data)
  theme(e.data.theme)
  send({type: "ready"})
  if (typed) send({type: "typed"})
  last = 0
  // At once, since a frame out of view draws nothing and has no animation frame.
  report()
})
// What somebody typed or chose is only here, so the page asks before it shows a newer version.
addEventListener("input", e => {
  if (typed || !e.isTrusted) return
  typed = true
  send({type: "typed"})
}, true)
// Keys pressed in a frame never reach the page, so Cmd K and Annotate page's
// Cmd Shift S go on by hand.
const mac = /mac|iphone|ipad/i.test(navigator.platform || "")
addEventListener("keydown", e => {
  const key = e.key.toLowerCase()
  const type = key === "k" && !e.shiftKey ? "search" : key === "s" && e.shiftKey ? "snap" : null
  if (!e.isTrusted || !type || e.altKey) return
  if (mac ? !e.metaKey || e.ctrlKey : !e.ctrlKey || e.metaKey) return
  e.preventDefault()
  e.stopImmediatePropagation()
  if (!e.repeat) send({type})
}, true)
addEventListener("DOMContentLoaded", () => {
  document.body.append(box)
  new ResizeObserver(measure).observe(document.body)
})
if (root.hasAttribute("data-ontic-snap")) {
  const postHeight = () => parent.postMessage({onticH: height()}, "*")
  addEventListener("load", () => {
    postHeight()
    document.fonts.ready.then(() => {
      postHeight()
      setTimeout(postHeight, 50)
    })
  })
}
