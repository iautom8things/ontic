// Picks one element in a document: hovering outlines it in `box` and names
// it in the box's label, a click or tap takes it and Escape gives up. The
// widget bridge runs it inside a widget's frame and app.js on Ontic's own
// pages. onPick gets describe(el), or null when they gave up, and `tag` words
// the label. Returns stop().
// A press on an element stops at the window, so it closes no sheet, focuses
// no field and opens no select on the way to the click that takes it.
const PRESSES = ["pointerdown", "mousedown", "pointerup", "mouseup"]
export function picker(doc, {box, label, onPick, skip = () => false, tag = name}) {
  const view = doc.defaultView
  const hit = e => (e.target instanceof view.Element && !skip(e.target) ? e.target : null)
  const over = e => {
    const el = hit(e)
    if (!el) return
    const r = el.getBoundingClientRect()
    Object.assign(box.style, {display: "block", left: r.left + "px", top: r.top + "px", width: r.width + "px", height: r.height + "px"})
    if (label) {
      label.textContent = tag(el)
      label.style.top = r.top >= 22 ? "-22px" : "100%"
    }
  }
  const press = e => {
    if (!hit(e)) return
    e.stopImmediatePropagation()
    if (e.type === "mousedown") e.preventDefault()
  }
  const click = e => {
    const el = hit(e)
    if (!el) return
    e.preventDefault()
    e.stopImmediatePropagation()
    stop()
    onPick(describe(el), el)
  }
  const key = e => {
    if (e.key !== "Escape") return
    e.preventDefault()
    stop()
    onPick(null)
  }
  view.addEventListener("pointerover", over, true)
  for (const type of PRESSES) view.addEventListener(type, press, true)
  view.addEventListener("click", click, true)
  view.addEventListener("keydown", key, true)
  function stop() {
    box.style.display = "none"
    view.removeEventListener("pointerover", over, true)
    for (const type of PRESSES) view.removeEventListener(type, press, true)
    view.removeEventListener("click", click, true)
    view.removeEventListener("keydown", key, true)
  }
  return stop
}

// What a pick tells the agent: where the element is, what it says, the
// start of its markup and its box in the viewport, all capped.
export function describe(el) {
  const r = el.getBoundingClientRect()
  const view = el.ownerDocument.defaultView
  return {
    selector: selector(el),
    label: name(el),
    text: (el.innerText || el.getAttribute("aria-label") || "").replace(/\s+/g, " ").trim().slice(0, 280),
    html: markup(el).slice(0, 600),
    rect: {x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.width), h: Math.round(r.height)},
    viewport: {w: view.innerWidth, h: view.innerHeight},
  }
}

// The element's markup without what signs the page: LiveView's session
// attributes and the values of hidden fields, such as a form's CSRF token.
function markup(el) {
  const copy = el.cloneNode(true)
  for (const n of [copy, ...copy.querySelectorAll("[data-phx-session], [data-phx-static], input[type=hidden]")]) {
    for (const a of ["data-phx-session", "data-phx-static"]) n.removeAttribute(a)
    if (n.matches("input[type=hidden]")) n.removeAttribute("value")
  }
  return copy.outerHTML
}

// The component that drew an element, as file:line, from the comments
// LiveView writes around each one in dev (debug_heex_annotations); null
// where there are none. Reading back from the element, a component that
// closed before it drew a sibling, so its opening comment is passed over.
export function source(el) {
  for (let n = el; n; n = n.parentNode) {
    let closed = 0
    for (let c = n; c; c = c.previousSibling) {
      if (c.nodeType !== 8) continue
      if (/^ <\/[\w.]+> /.test(c.nodeValue)) { closed++; continue }
      const at = c.nodeValue.match(/^ <[\w.]+> ([\w./-]+\.(?:ex|heex)):(\d+) /)
      if (!at) continue
      if (closed === 0) return `${at[1]}:${at[2]}`
      closed--
    }
  }
  return null
}

// The element as a person names it: its tag, then its text or label.
export function name(el) {
  const words = (el.getAttribute("aria-label") || el.innerText || "").replace(/\s+/g, " ").trim()
  const tag = el.tagName.toLowerCase()
  return words ? `${tag} "${words.length > 40 ? words.slice(0, 40) + "…" : words}"` : tag
}

function selector(el) {
  const parts = []
  for (let n = el; n?.nodeType === 1 && parts.length < 6; n = n.parentElement) {
    if (n.id && n.ownerDocument.querySelectorAll("#" + CSS.escape(n.id)).length === 1) {
      parts.unshift("#" + CSS.escape(n.id))
      break
    }
    const same = [...(n.parentElement?.children || [])].filter(c => c.tagName === n.tagName)
    parts.unshift(n.tagName.toLowerCase() + (same.length > 1 ? `:nth-of-type(${same.indexOf(n) + 1})` : ""))
  }
  return parts.join(" > ").slice(0, 300)
}
