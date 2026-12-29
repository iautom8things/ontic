// A tap that needs Ontic while the page has no connection (ontic.web.shell.req.lost_tap).
// LiveView throws it away without a word, so this stops it and says so beside what they tapped.
// Nothing is kept and nothing is sent later: what they saw may have changed by then. What only
// moves things on the page goes on: links, fields, folding, and a sheet that opens. boot.js
// starts it, since the buttons are there before app.js is.
const root = document.documentElement
const SHOWN = 4000
let mounted = false, timer = null

// The Reconnect hook sets data-waking while it asks whether the connection of a page that was
// hidden still answers.
const connected = () => !("waking" in root.dataset) && Boolean(
  window.liveSocket?.main?.isConnected() && document.querySelector("[data-phx-main].phx-connected"))

const live = () => document.querySelector("[data-phx-main]")

// Whether a phx-click sends an event: a plain one does, and a JS command that pushes. One that
// also opens a sheet shows what it holds.
const sends = click =>
  !click.startsWith("[") || (click.includes('["push"') && !click.includes('"data-state","open"'))

const say = el => {
  let note = document.getElementById("lost-tap")
  if (!note) {
    note = document.createElement("div")
    note.id = "lost-tap"
    // The top layer, over any dialog.
    note.popover = "manual"
    note.setAttribute("role", "alert")
    note.className = "pointer-events-none fixed inset-auto m-0 w-max max-w-[calc(100vw-1rem)] rounded-md bg-ink px-3 py-2 text-body-sm font-semibold text-canvas shadow-pop"
    document.body.append(note)
    note.showPopover?.()
  }
  note.textContent = "Not connected yet. Nothing was sent."
  const at = el.getBoundingClientRect(), {width, height} = note.getBoundingClientRect()
  const left = at.left + at.width / 2 - width / 2
  const top = at.top - height - 8
  note.style.left = Math.max(8, Math.min(left, innerWidth - width - 8)) + "px"
  note.style.top = Math.max(8, Math.min(top < 8 ? at.bottom + 8 : top, innerHeight - height - 8)) + "px"
  clearTimeout(timer)
  timer = setTimeout(() => note.remove(), SHOWN)
}

const refuse = (event, el) => {
  event.preventDefault()
  event.stopImmediatePropagation()
  say(el)
}

export function answerLostTaps() {
  window.addEventListener("phx:page-loading-stop", () => { mounted = true })
  document.addEventListener("click", event => {
    const el = event.target.closest?.("[phx-click]")
    if (!el || !live() || connected() || !sends(el.getAttribute("phx-click"))) return
    // A link or a field in a row that takes taps does its own work.
    const own = event.target.closest("a[href]:not([href='#']), summary, label, input, select, textarea")
    if (own && own !== el && el.contains(own)) return
    refuse(event, el)
  }, true)
  // The composer keeps what was typed before its hook was there.
  document.addEventListener("input", event => {
    if (!mounted && event.target.id === "composer-input") event.target.typedEarly = true
  }, true)
  document.addEventListener("submit", event => {
    const form = event.target
    // Until the page is connected the first time, no code of the page answers a submit. The
    // browser would load the page again, with what they typed in its address.
    const waits = form.hasAttribute("phx-submit") ||
      (!mounted && !form.hasAttribute("action") && form.method !== "dialog")
    if (waits && live() && !connected()) refuse(event, event.submitter || form)
  }, true)
}
