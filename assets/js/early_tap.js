// A tap on Update or Retry while the page has no connection (ontic.web.shell.req.update_button).
// LiveView throws such a tap away without a word. This keeps it for 5 seconds and sends it once
// the page is connected, if the button still offers what they saw. After that, or when the page
// was hidden, the tap is gone and the button says so. boot.js starts it, since the button is
// there before app.js is.
import {placeUpdateButton} from "./update_place.js"

const HOLD = 5000
const root = document.documentElement
let held = null, sent = null, timer = null

const connected = () =>
  Boolean(window.liveSocket?.isConnected() && document.querySelector("[data-phx-main].phx-connected"))

// "connecting" or "lost". The button holds both words and shows one.
const say = word => { word ? root.dataset.updateTap = word : delete root.dataset.updateTap }

const drop = () => {
  if (!held && !sent) return
  held = sent = null
  say("lost")
}

function tick() {
  if (!connected()) {
    if (sent || Date.now() >= held?.until) drop()
    return
  }
  const tap = held
  held = null
  say(null)
  // A tap that went out waits for its answer: a phone that wakes can hold a dead connection.
  if (!sent?.isConnected || !sent.classList.contains("phx-click-loading")) sent = null
  if (!sent) timer = clearInterval(timer)
  const button = tap && document.getElementById(tap.id)
  if (tap && Date.now() < tap.until && button?.dataset.drawn === tap.drawn) button.click()
}

// Its hook places the button once the page is connected.
const place = () => {
  if (connected()) return
  placeUpdateButton((button, style) => button.setAttribute("style", style))
  setTimeout(place, 100)
}

export function keepEarlyTaps() {
  place()
  document.addEventListener("click", event => {
    const button = event.target.closest?.("#update-all, #update-retry")
    if (!button) return
    timer ||= setInterval(tick, 100)
    if (connected()) {
      sent = button
      return
    }
    event.preventDefault()
    event.stopImmediatePropagation()
    held ||= {id: button.id, drawn: button.dataset.drawn, until: Date.now() + HOLD}
    say("connecting")
  }, true)
  document.addEventListener("visibilitychange", () => { if (document.hidden) drop() })
  window.addEventListener("pagehide", drop)
}
