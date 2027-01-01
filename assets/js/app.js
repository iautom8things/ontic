// Ontic's browser code: the LiveView socket and the shell's hooks. Every
// color and duration it uses reads a look token at runtime.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/ontic"
import topbar from "../vendor/topbar"
import {observeCode} from "./highlight.js"
import {Annotator} from "./annotator.js"
import {Ink} from "./ink.js"
import {ShortcutKeys} from "./shortcuts.js"
import {PageSnap, TopLayer} from "./page_snap.js"
import {Comeback} from "./comeback.js"
import {PushAside} from "./push_aside.js"
import {Trees} from "./open_trees.js"
import {connectParams} from "./connect_params.js"
import {FrameLink, inFrame} from "./frame.js"
import {readDraft} from "./stored_drafts.js"
import {ThreadScroll} from "./thread_scroll.js"
import {initTouchGestures} from "./touch_gestures.js"
import {initRowSwipe, preserveRowSwipe} from "./row_swipe.js"
import {initThreadTouch} from "./thread_touch.js"
import {connectionBack, connectionLost, putBack, typedTextOpen} from "./typed_text.js"

const root = document.documentElement
const token = name => getComputedStyle(root).getPropertyValue(`--o-${name}`).trim()
const ms = name => {
  const value = token(name)
  return value.endsWith("ms") ? parseFloat(value) : parseFloat(value) * 1000 || 0
}
const reducedMotion = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches
const THEME_COOKIE = "theme"

// Sets data-theme on the open page at once with a 1-frame transition kill so
// cards, inputs and surfaces repaint together with zero checkerboard flash,
// stores the choice in the cookie the server reads for first paint, and tells
// every open theme switch.
let themeSwitchFrame = null
const pickTheme = choice => {
  if (themeSwitchFrame) {
    cancelAnimationFrame(themeSwitchFrame)
    themeSwitchFrame = null
  }
  root.dataset.themeSwitching = "true"
  if (choice === "system") delete root.dataset.theme
  else root.dataset.theme = choice
  // Force one layout/style flush while transitions are disabled.
  void root.offsetWidth
  document.cookie = `${THEME_COOKIE}=${choice}; path=/; max-age=31536000; samesite=lax`
  window.dispatchEvent(new CustomEvent("ontic:theme-changed"))
  themeSwitchFrame = requestAnimationFrame(() => {
    themeSwitchFrame = requestAnimationFrame(() => {
      themeSwitchFrame = null
      delete root.dataset.themeSwitching
    })
  })
}
// A page with nowhere to put a dropped file keeps itself: the browser would open the
// file in its place. A field that takes files prevents the default first.
for (const type of ["dragover", "drop"]) {
  window.addEventListener(type, event => {
    if (event.defaultPrevented || !event.dataTransfer?.types.includes("Files")) return
    if (event.target.closest?.("input[type=file]")) return
    event.preventDefault()
    event.dataTransfer.dropEffect = "none"
  })
}

window.addEventListener("ontic:theme", event => pickTheme(event.detail.choice))

const themeColor = document.querySelector('meta[name="theme-color"]')
const syncThemeColor = () => {
  const canvas = token("canvas")
  if (themeColor && canvas) themeColor.content = canvas
}
syncThemeColor()
window.addEventListener("ontic:theme-changed", syncThemeColor)
window.addEventListener("ontic:look", syncThemeColor)
matchMedia("(prefers-color-scheme: dark)").addEventListener("change", syncThemeColor)

function viewportDebug(viewport) {
  const node = classes => {
    const el = document.createElement("div")
    el.className = "fixed layer-toast pointer-events-none " + classes
    el.setAttribute("aria-hidden", "true")
    el.dataset.vvDebug = ""
    document.body.append(el)
    return el
  }
  const pill = node("right-2 mt-2 rounded-md bg-glass backdrop-blur-sm p-2 text-ink font-mono text-caption whitespace-pre")
  // Split the lines so both remain visible when the edges coincide.
  const shellLine = node("left-0 w-1/2 h-px -translate-y-full bg-turn")
  const dockLine = node("right-0 w-1/2 h-px -translate-y-full bg-live-ink")
  const bottom = id => document.getElementById(id)?.getBoundingClientRect().bottom
  const px = value => value == null ? "-" : Math.round(value)
  const mark = (line, y) => {
    if (line.hidden !== (y == null)) line.hidden = y == null
    if (y != null && line.style.top !== y + "px") line.style.top = y + "px"
  }
  return (keyboard, open) => {
    const {height, offsetTop, pageTop, scale} = viewport
    const shell = bottom("shell"), main = bottom("main"), dock = bottom("composer-dock")
    const text = [
      `vv.h ${px(height)} vv.top ${px(offsetTop)} vv.pageTop ${px(pageTop)}`,
      `vv.scale ${scale.toFixed(2)} innerH ${innerHeight}`,
      `scrollY ${px(scrollY)} docH ${root.clientHeight} kb ${px(keyboard)} open ${+open}`,
      `shell ${px(shell)} main ${px(main)} dock ${px(dock)}`
    ].join("\n")
    if (pill.textContent !== text) pill.textContent = text
    mark(pill, offsetTop)
    mark(shellLine, shell)
    mark(dockLine, dock)
  }
}

// One test for typing on glass: a touch phone, in either orientation, gets
// html[data-phone-keys]. There Return adds a line (the composer hooks) and no
// hint names keys (app.css's phone-keys variant). An iPad, with or without a
// keyboard, sends on Enter and keeps its hints.
const coarse = matchMedia("(hover: none) and (pointer: coarse)")
const markPhoneKeys = () => root.toggleAttribute("data-phone-keys",
  coarse.matches && Math.min(innerWidth, screen.width, screen.height) <= 760)
coarse.addEventListener("change", markPhoneKeys)
window.addEventListener("resize", markPhoneKeys)
window.addEventListener("orientationchange", markPhoneKeys)
markPhoneKeys()

// Safari pans the visual viewport. Android can instead resize the layout
// viewport itself. Use the resting height to detect either keyboard, but
// always place the shell in the visible rectangle exactly once.
const viewport = window.visualViewport
if (viewport) {
  const touch = matchMedia("(hover: none) and (pointer: coarse)")
  let restingHeight = innerHeight
  let width = innerWidth
  const debug = new URLSearchParams(location.search).has("vv_debug") ? viewportDebug(viewport) : null
  let applied
  let frame
  const measure = () => {
    frame = null
    const {height, offsetTop, scale} = viewport
    const active = document.activeElement
    const editing = active?.matches("textarea:read-write, input:read-write") || active?.isContentEditable
    if (width !== innerWidth || !editing) {
      width = innerWidth
      restingHeight = innerHeight
    }
    const keyboard = Math.max(innerHeight - height, restingHeight - innerHeight)
    const open = touch.matches && !!editing && scale <= 1.05 && keyboard > 120 && height >= 80
    // On iOS Safari with a fixed #shell, focusing an input pans window.scrollY and shrinks
    // visualViewport.height by the same offset, leaving a dead void above Safari's floating bar.
    // Resetting document scroll reclaims that height without affecting document-scrolling pages.
    if (open && document.getElementById("shell") && (scrollY > 0 || offsetTop > 0)) {
      window.scrollTo(0, 0)
    }
    const curH = viewport.height >= 80 ? viewport.height : height
    const curTop = viewport.offsetTop
    const curKb = Math.max(innerHeight - curH, restingHeight - innerHeight)
    root.toggleAttribute("data-composer-focus", open && active.id === "composer-input")
    if (open && (applied?.height !== curH || applied.offsetTop !== curTop || applied.keyboard !== curKb)) {
      applied = {height: curH, offsetTop: curTop, keyboard: curKb}
      root.style.setProperty("--o-vv-h", curH + "px")
      root.style.setProperty("--o-vv-top", curTop + "px")
      root.style.setProperty("--o-kb-h", curKb + "px")
      root.toggleAttribute("data-keyboard-open", true)
      window.dispatchEvent(new Event("ontic:viewport"))
    } else if (!open && applied) {
      applied = null
      root.removeAttribute("data-keyboard-open")
      for (const name of ["--o-vv-h", "--o-vv-top", "--o-kb-h"]) root.style.removeProperty(name)
      if (!root.style.length) root.removeAttribute("style")
      window.dispatchEvent(new Event("ontic:viewport"))
    }
    debug?.(curKb, open)
  }
  const schedule = () => { frame ??= requestAnimationFrame(measure) }
  // Safari can finish moving its chrome after the last resize event.
  let timers = []
  const settle = () => {
    schedule()
    timers.forEach(clearTimeout)
    timers = [100, 350, 650].map(delay => setTimeout(schedule, delay))
  }
  window.addEventListener("pagehide", () => {
    timers.forEach(clearTimeout)
    cancelAnimationFrame(frame)
    frame = null
  })
  window.addEventListener("scroll", schedule, {passive: true})
  if (debug) {
    window.addEventListener("phx:navigate", schedule)
  }
  window.addEventListener("orientationchange", settle)
  viewport.addEventListener("resize", settle)
  viewport.addEventListener("scroll", schedule)
  window.addEventListener("resize", schedule)
  window.addEventListener("pageshow", schedule)
  document.addEventListener("focusin", settle)
  document.addEventListener("focusout", settle)
  document.addEventListener("visibilitychange", schedule)
  touch.addEventListener("change", schedule)
  schedule()
}

// System, Light and Dark (the theme segment, Controls.segmented/1).
const ThemeSegment = {
  mounted() {
    this.sync()
    this.follow = () => this.sync()
    window.addEventListener("ontic:theme-changed", this.follow)
    this.el.addEventListener("click", event => {
      const button = event.target.closest("[data-value]")
      if (button) pickTheme(button.dataset.value)
    })
  },
  destroyed() {
    window.removeEventListener("ontic:theme-changed", this.follow)
  },
  sync() {
    const current = root.dataset.theme || "system"
    this.el.querySelectorAll("[data-value]").forEach(button => {
      const lit = button.dataset.value === current
      button.setAttribute("aria-checked", String(lit))
      button.dataset.state = lit ? "lit" : "unlit"
    })
  },
}

// Asks before a page with unsaved text is left (STYLE.md, State: dirty).
// The element guards while a field in it holds text other than its
// data-saved value, the saved text, with line breaks read as LF the way the
// server compares them. A LiveView link asks with confirm(), and so does
// browser Back or a swipe back (popstate), which goes back to the page's
// entry when the answer is to stay. A reload, a plain link or closing the
// tab asks through beforeunload. data-leave holds the question.
let leaveGuard = null
const asLF = text => text.replace(/\r\n?/g, "\n")
const LeaveGuard = {
  mounted() {
    leaveGuard = this
    this.onClick = event => {
      const link = event.target?.closest?.("a[data-phx-link]")
      if (!link || !this.dirty() || event.defaultPrevented) return
      if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
      if (window.confirm(this.question())) {
        this.leaving = true
        return
      }
      event.preventDefault()
      event.stopImmediatePropagation()
    }
    this.onBeforeUnload = event => {
      if (!this.dirty()) return
      event.preventDefault()
      event.returnValue = ""
    }
    window.addEventListener("click", this.onClick, true)
    window.addEventListener("beforeunload", this.onBeforeUnload)
  },
  updated() { this.leaving = false },
  destroyed() {
    if (leaveGuard === this) leaveGuard = null
    window.removeEventListener("click", this.onClick, true)
    window.removeEventListener("beforeunload", this.onBeforeUnload)
  },
  // The browser has already moved when popstate fires. LiveView still holds
  // the page's location and history position, so staying steps back to its
  // entry; LiveView ignores that second popstate, which lands where it is.
  onPopState(event) {
    const here = this.liveSocket.currentLocation
    if (!this.dirty() || here.pathname + here.search === location.pathname + location.search) return
    if (window.confirm(this.question())) {
      this.leaving = true
      return
    }
    event.stopImmediatePropagation()
    const from = this.liveSocket.currentHistoryPosition
    const to = event.state?.position
    history.go(Number.isInteger(from) && Number.isInteger(to) && to !== from ? from - to : 1)
  },
  dirty() {
    if (this.leaving) return false
    const own = Array.from(this.el.querySelectorAll("[data-saved]"))
    return own.concat(Array.from(this.framed()?.querySelectorAll("[data-saved]") ?? []))
      .some(field => asLF(this.held(field)) !== asLF(field.dataset.saved))
  },
  // The page of a linked machine in a frame has a guard of its own, which hears nothing of what is
  // tapped around it (OnticWeb.SetupPageLive).
  framed() {
    return this.el.querySelector("iframe")?.contentDocument?.querySelector("[phx-hook=LeaveGuard]")
  },
  question() { return this.framed()?.dataset.leave || this.el.dataset.leave },
  // A picker's data-saved sits on the box of its radio inputs.
  held(field) {
    return "value" in field ? field.value : field.querySelector("input:checked")?.value ?? ""
  },
}
// Bound before liveSocket.connect() binds LiveView's own popstate listener,
// so the guard answers first and can stop it.
window.addEventListener("popstate", event => {
  clearTraversal()
  leaveGuard?.onPopState(event)
}, true)

// WebKit can reuse navigation.currentEntry.key across LiveView pushes.
// Stamp the push itself so we don't spend an extra History API call per
// patch against WebKit's limit. A replace keeps the current visit.
const visitKey = () => crypto.getRandomValues(new Uint32Array(4)).join("-")
const replaceState = history.replaceState.bind(history)
history.replaceState = (...args) => {
  clearTraversal()
  return replaceState(...args)
}
const pushState = history.pushState.bind(history)
history.pushState = (state, ...args) => {
  clearTraversal()
  // A phone sheet's entry (Surfaces.sheet/1) keeps the page's address and
  // LiveView's position on purpose: it is a step the back gesture undoes.
  if (state?.position != null && !state.onticSheet) {
    const url = args[1]
    if (url == null || new URL(url, document.baseURI).href === location.href) {
      return history.replaceState({...state, onticVisit: history.state?.onticVisit}, ...args)
    }
    state = {...state, onticVisit: visitKey()}
  }
  return pushState(state, ...args)
}

// LiveView writes its own position before navigating. A full or blocked
// store must not prevent that navigation or leave a stale branch on disk.
const tabStorage = {
  getItem(key) {
    try { return sessionStorage.getItem(key) } catch { return null }
  },
  setItem(key, value) {
    try { sessionStorage.setItem(key, value) } catch { this.removeItem(key) }
  },
  removeItem(key) {
    try { sessionStorage.removeItem(key) } catch { /* storage blocked */ }
  },
}

const usageKey = "ontic:usage-domain"
window.addEventListener("phx:usage-domain", ({detail: {pin}}) => {
  if (pin === "auto") tabStorage.removeItem(usageKey)
  else tabStorage.setItem(usageKey, pin)
})

// The rail's project filter is this tab's, and goes with it from page to page.
const railProjectKey = "ontic:rail-project"
window.addEventListener("phx:rail-project", ({detail: {project}}) => {
  if (project) tabStorage.setItem(railProjectKey, project)
  else tabStorage.removeItem(railProjectKey)
})

const lessMotion = () => window.matchMedia("(prefers-reduced-motion: reduce)").matches

// Shows which row it is, for a moment. With less motion the color stands and goes, with no fade.
const lightRow = row => {
  const lit = {backgroundColor: "color-mix(in oklab, var(--o-ink) 14%, transparent)"}
  row.animate(lessMotion() ? [lit, lit] : [lit, {...lit, offset: 0.5}, {}], 1600)
}

// From the mark a pinned row left in its tree to the row on top.
window.addEventListener("phx:rail-pin", ({detail: {id}}) => {
  const row = document.getElementById(id)
  if (!row) return
  row.scrollIntoView({block: "center", behavior: lessMotion() ? "auto" : "smooth"})
  row.focus({preventScroll: true})
  lightRow(row)
})

// A row they just pinned lights once it stands among the pins, which takes the server a moment.
// The move takes focus from a button in the row, so the keyboard goes on from the row.
window.addEventListener("phx:rail-pinned", ({detail: {id}}) => {
  const within = document.activeElement?.closest(".o-triage-row")?.contains(document.getElementById(id))
  const until = performance.now() + 3000
  const look = () => {
    const row = document.getElementById(id)
    if (row?.closest("#rail-pins, #threads-pins")) {
      if (within && document.activeElement === document.body) row.focus({preventScroll: true})
      lightRow(row)
    } else if (performance.now() < until) requestAnimationFrame(look)
  }
  look()
})

const historyKey = "ontic:history"
const departureKey = "ontic:departure"
const traversalKey = "ontic:traversal"
let pendingTraversal = null
let activeUnload = null
let visits = []
let cursor = -1

function restoreVisits(kind) {
  let departure
  const target = tabStorage.getItem(traversalKey)
  tabStorage.removeItem(traversalKey)
  visits = []
  try {
    const saved = JSON.parse(tabStorage.getItem(historyKey))
    departure = JSON.parse(tabStorage.getItem(departureKey))
    if (Array.isArray(saved) && saved.every(key => typeof key === "string" && key.trim())) {
      visits = saved.slice(-50)
    }
  } catch { /* Ignore broken JSON. */ }

  tabStorage.removeItem(departureKey)
  const index = visits.indexOf(history.state?.onticVisit)
  const activation = window.navigation?.activation
  const from = activation?.from?.url
  const localSource = from && new URL(from).origin === location.origin
  if (index < 0) {
    // A local referrer alone cannot distinguish a push from location.replace.
    const local = document.referrer && new URL(document.referrer).origin === location.origin
    // WebKit can report a push without activation.from after a LiveView patch.
    const grew = Number.isInteger(departure?.length) && departure.length > 0 && history.length > departure.length
    const pushed = activation
      ? activation.navigationType === "push" && (from ? localSource : grew)
      : grew
    visits.length = kind === "navigate" && local && pushed ? visits.indexOf(departure?.key) + 1 : 0
  } else if (kind !== "reload" && visits[index] !== target) {
    // An external replacement can sit on either side of the restored visit.
    if (activation?.navigationType !== "traverse" || !localSource) visits = [visits[index]]
  }
}

restoreVisits(performance.getEntriesByType("navigation")[0]?.type)

function showHistory() {
  for (const button of document.querySelectorAll("button[data-history]")) {
    const back = button.dataset.history === "back"
    button.disabled = back ? cursor <= 0 : cursor >= visits.length - 1
    if (!/Mac|iPhone|iPad/.test(navigator.platform)) {
      button.title = back ? "Back (Alt+Left)" : "Forward (Alt+Right)"
    }
  }
}

function recordVisit(newRoute = false) {
  if (cursor < 0 && !document.getElementById("shell")) return
  let key = history.state?.onticVisit
  if (!key) {
    key = newRoute && cursor >= 0 ? visits[cursor] : visitKey()
    history.replaceState({...history.state, onticVisit: key}, "")
  }
  const index = visits.indexOf(key)
  if (index >= 0) {
    cursor = index
  } else {
    if (newRoute) visits = visits.slice(0, cursor + 1)
    else if (cursor >= 0) visits = []
    visits.push(key)
    visits = visits.slice(-50)
    cursor = visits.length - 1
  }
  tabStorage.setItem(historyKey, JSON.stringify(visits))
  showHistory()
}

function clearTraversal() {
  activeUnload = null
  pendingTraversal = null
}

// Native traversal lets LeaveGuard veto a move before LiveView handles it.
function moveHistory(delta) {
  const target = visits[cursor + delta]
  if (!target) return
  pendingTraversal = target
  history.go(delta)
}

const HistoryButtons = {
  mounted() {
    // Let LiveView install its initial history state before stamping it.
    if (cursor < 0) recordVisit()
    else showHistory()
    this.el.addEventListener("click", event => {
      const button = event.target.closest("button[data-history]")
      if (button && !button.disabled) moveHistory(button.dataset.history === "back" ? -1 : 1)
    })
  },
}

window.addEventListener("phx:navigate", ({detail}) => {
  clearTraversal()
  if (!detail.pop) recordVisit(true)
})
// LiveView skips phx:navigate on a jump between visits to the same URL.
// LeaveGuard runs in capture and stops a cancelled traversal first.
window.addEventListener("popstate", () => recordVisit())
// Same-document moves (including a veto) clear the target in capture.
// Only a departing document hands it to the next page.
for (const type of ["pointerdown", "keydown", "click", "input"]) {
  window.addEventListener(type, clearTraversal, true)
}
window.navigation?.addEventListener("navigateerror", clearTraversal)
window.navigation?.addEventListener("currententrychange", clearTraversal)
window.navigation?.addEventListener("navigate", event => {
  if (event.navigationType !== "traverse") clearTraversal()
})
// Each unload consumes one request, even if a prompt or response aborts it.
window.addEventListener("beforeunload", () => {
  activeUnload = pendingTraversal
  pendingTraversal = null
}, true)
window.addEventListener("pagehide", () => {
  if (cursor >= 0) {
    tabStorage.setItem(departureKey, JSON.stringify({key: visits[cursor], length: history.length}))
  }
  if (activeUnload) tabStorage.setItem(traversalKey, activeUnload)
  clearTraversal()
})
window.addEventListener("pageshow", event => {
  clearTraversal()
  if (event.persisted) {
    restoreVisits("back_forward")
    recordVisit()
  }
})

// The reconnect banner. A blip under GRACE shows nothing; past it the banner
// reads lost, still reconnecting after 5 seconds with Try now, and back with
// the time and Dismiss once the socket returns, gone after 12 seconds. "Back"
// shows only after "lost" did. While lost, html carries data-offline, which
// app.css's offline variant reads to stop what looks live. While Ontic's database
// does not answer it says that instead: the server tells an open page, and a page
// that broke over it asks /up. The same two ways tell it that Ontic restarts.
const GRACE = 2000
const Reconnect = {
  mounted() {
    this.banner = this.el.querySelector("#reconnect-banner")
    this.timers = []
    this.hiddenAt = document.hidden ? Date.now() : null
    this.onVisibility = () => {
      if (document.hidden) {
        this.hiddenAt = Date.now()
        return
      }
      const hiddenAt = this.hiddenAt
      this.hiddenAt = null
      if (hiddenAt !== null && Date.now() - hiddenAt >= 5000) this.probe()
    }
    document.addEventListener("visibilitychange", this.onVisibility)
    this.handleEvent("database", ({gone, hand}) => gone ? this.databaseGone(hand) : this.returned())
    this.handleEvent("restarting", ({update}) => this.restarting(update))
    this.el.addEventListener("click", event => {
      const action = event.target.closest("[data-reconnect]")?.dataset.reconnect
      if (action === "try") this.retry()
      if (action === "dismiss") this.hide()
    })
  },
  disconnected() {
    connectionLost()
    delete root.dataset.waking
    const form = document.getElementById("composer")
    if (form && hasAttachments(form)) {
      interruptedDraft = {thread: form.dataset.thread, draft: liveSocket.main?.getHook(form)?.draft}
    }
    clearTimeout(this.probeTimer)
    // A new drop makes an earlier "back" stale.
    if (this.banner.dataset.state === "back") this.hide()
    this.clear()
    this.down = true
    this.timers.push(setTimeout(() => {
      if (!this.lost) this.show("lost")
      this.lost = true
      this.offline(true)
    }, GRACE))
    this.timers.push(setTimeout(async () => {
      if (!["database", "restarting"].includes(this.banner.dataset.state)) this.show("still")
      const why = await fetch(prefix + "/up", {cache: "no-store", signal: AbortSignal.timeout(5000)})
        .then(answer => answer.text(), () => "")
      if (!this.down) return
      if (why.startsWith("database")) this.databaseGone(why.endsWith("hand"))
      else if (why === "restarting") this.restarting(false)
      else if (this.banner.dataset.state !== "restarting") this.show("still")
    }, 5000))
  },
  reconnected() {
    connectionBack()
    this.down = false
    this.returned()
  },
  databaseGone(hand) {
    this.banner.querySelector("[data-hand]").hidden = !hand
    this.instead("database")
  },
  restarting(update) {
    const line = this.banner.querySelector("[data-update]")
    // /up does not know of the update that the server told.
    if (update || this.banner.dataset.state !== "restarting") line.hidden = !update
    this.instead("restarting")
  },
  // What the banner says in place of a lost connection.
  instead(state) {
    this.clear()
    this.lost = true
    this.show(state)
    this.offline(true)
  },
  returned() {
    clearTimeout(this.probeTimer)
    const lost = this.lost
    this.lost = false
    this.clear()
    this.offline(false)
    if (!lost) return
    const now = new Date()
    const twelve = localStorage.getItem("ontic-clock") !== "24"
    const options = {hour: twelve ? "numeric" : "2-digit", minute: "2-digit", hourCycle: twelve ? "h12" : "h23"}
    let time
    try {
      time = now.toLocaleTimeString("en-US", {...options, timeZone: localStorage.getItem("ontic-zone") || undefined})
    } catch {
      time = now.toLocaleTimeString("en-US", options)
    }
    this.banner.querySelector("[data-back-time]").textContent = time
    this.show("back")
    this.timers.push(setTimeout(() => this.hide(), 12000))
  },
  destroyed() {
    document.removeEventListener("visibilitychange", this.onVisibility)
    delete root.dataset.waking
    this.down = false
    clearTimeout(this.probeTimer)
    this.clear()
    this.offline(false)
  },
  offline(on) {
    if (on) root.dataset.offline = ""
    else delete root.dataset.offline
  },
  show(state) {
    this.banner.dataset.state = state
    this.banner.hidden = false
  },
  hide() {
    this.clear()
    this.banner.hidden = true
  },
  clear() {
    this.timers.forEach(clearTimeout)
    this.timers = []
  },
  probe() {
    clearTimeout(this.probeTimer)
    const socket = this.liveSocket.getSocket()
    let timer
    // Until the answer comes, a tap could go out on a dead connection (lost_tap.js).
    if (!socket.ping(() => { clearTimeout(timer); delete root.dataset.waking })) return
    root.dataset.waking = ""
    timer = this.probeTimer = setTimeout(() => {
      delete root.dataset.waking
      this.retry()
    }, 2000)
  },
  // The server answers a close with code 1000, and for that LiveView loads the page anew after 5 to
  // 10 seconds, unless it is the one that closes.
  retry() {
    this.liveSocket.disconnect(() => this.liveSocket.connect())
  },
}

// An info toast clears itself 5 seconds after its latest message; an error
// waits for Dismiss. A new message in the same toast starts the 5 seconds
// again.
const Toast = {
  mounted() { this.arm() },
  updated() { this.arm() },
  destroyed() { clearTimeout(this.timer) },
  arm() {
    clearTimeout(this.timer)
    if (this.el.dataset.key !== "info") return
    this.timer = setTimeout(() => this.pushEvent("lv:clear-flash", {key: "info"}), 5000)
  },
}

// A look change eases colors over instead of jumping.
const LookStyle = {
  mounted() { this.look = this.el.textContent },
  updated() {
    // Another page draws the same look again.
    if (this.look === this.el.textContent) return
    this.look = this.el.textContent
    // Widgets that inherit the theme take the new look too (PartComponents).
    window.dispatchEvent(new CustomEvent("ontic:look"))
    if (reducedMotion()) return
    root.classList.add("look-changing")
    clearTimeout(this.timer)
    this.timer = setTimeout(() => root.classList.remove("look-changing"), ms("dur-look") + 200)
  },
}

// A tab whose place remembers a child (data-remember="/projects/") links to
// the last child page opened, kept across reloads. It records only a page
// one segment under the prefix, so /projects/new and /projects/x/edit never
// stick, and it puts the href back after a LiveView patch rewrites it.
const RememberTab = {
  mounted() { this.sync() },
  updated() { this.sync() },
  sync() {
    const prefix = this.el.dataset.remember
    if (!prefix) return
    const key = `ontic:last:${prefix}`
    const rest = location.pathname.startsWith(prefix) ? location.pathname.slice(prefix.length) : null
    if (rest && /^[^/]+$/.test(rest) && rest !== "new") localStorage.setItem(key, location.pathname)
    const last = localStorage.getItem(key)
    if (last) this.el.setAttribute("href", last)
  },
}

// data-copy-here puts the address this browser is on before a data-copy path.
// Every Copy control: a button with data-copy (the text) or data-copy-from
// (a selector whose text it copies, such as a hidden source). Its
// [data-copy-label] reads "Copied" for a moment; a second click inside that
// moment restarts it and still restores the first label.
const copied = new WeakMap()

async function copyToClipboard(text) {
  try {
    if (navigator.clipboard) {
      await navigator.clipboard.writeText(text)
      return true
    }
  } catch {
    // Clipboard permissions can be denied even when the API is available.
  }

  const focused = document.activeElement
  // Focus goes back with a ring only where one showed: a click draws none.
  const focusVisible = focused?.matches(":focus-visible")
  const field = document.createElement("textarea")
  field.value = text
  field.readOnly = true
  field.tabIndex = -1
  field.className = "fixed top-0 left-0 opacity-0 pointer-events-none"
  document.body.append(field)
  try {
    field.select()
    return document.execCommand("copy")
  } catch {
    return false
  } finally {
    field.remove()
    focused?.focus({preventScroll: true, focusVisible})
  }
}

// A fence's Copy (data-copy-code) copies its source, one line per span, and
// its "Show all n lines" (data-show-all) opens the rest of it where it sits:
// ontic:reveal stops the thread following, so the next patch of a reply
// still arriving does not scroll the block's first lines away.
document.addEventListener("click", async event => {
  const collapse = event.target.closest("[data-collapse-code]")
  if (collapse) {
    window.dispatchEvent(new CustomEvent("ontic:reveal"))
    const block = collapse.closest(".md-code")
    const main = block.closest("#main")
    const top = () => block.getBoundingClientRect().top - main.getBoundingClientRect().top
    const before = main && top()
    const inset = parseFloat(getComputedStyle(collapse.closest(".md-code-bar")).top) || 0
    block.removeAttribute("data-all")
    if (main) {
      main.scrollTop += top() - before
      // A final fence can shrink the scroll range past the old reading position.
      const after = top()
      if (after > before + 1 && after < inset) main.scrollTop += after - inset
      window.dispatchEvent(new CustomEvent("ontic:moved"))
    }
    block.querySelector("[data-show-all]")?.focus({preventScroll: true})
    return
  }
  const more = event.target.closest("[data-show-all]")
  if (more) {
    more.closest(".md-code")?.setAttribute("data-all", "")
    window.dispatchEvent(new CustomEvent("ontic:reveal"))
    return
  }
  const button = event.target.closest("[data-copy], [data-copy-from], [data-copy-code]")
  if (!button) return
  event.preventDefault()
  event.stopPropagation()
  const from = button.dataset.copyFrom && document.getElementById(button.dataset.copyFrom)
  const lines = "copyCode" in button.dataset
    ? [...(button.closest(".md-code")?.querySelectorAll(".l") || [])].map(l => l.textContent === "\n" ? "" : l.textContent)
    : null
  const text = lines ? lines.join("\n") : from ? from.textContent : ("copyHere" in button.dataset ? location.origin : "") + (button.dataset.copy || "")
  if (!await copyToClipboard(text)) return
  const label = button.querySelector("[data-copy-label]")
  if (!label) return
  const prior = copied.get(label)
  if (prior) clearTimeout(prior.timer)
  const was = prior ? prior.was : label.textContent
  label.textContent = "Copied"
  const timer = setTimeout(() => { label.textContent = was; copied.delete(label) }, 1400)
  copied.set(label, {was, timer})
}, true)

// What each path of this page starts with (OnticWeb.Paths).
const prefix = document.querySelector("meta[name='prefix']")?.content || ""
const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
const liveSocket = new LiveSocket(prefix + "/live", Socket, {
  // Alerts come over this connection. Phoenix leaves a hidden page without it, so after an update
  // a closed window of Ontic.app or a tab in the background would alert of nothing until seen.
  reconnectWhenHidden: Boolean(window.webkit?.messageHandlers?.onticNotify) ||
    ("Notification" in window && Notification.permission === "granted"),
  params: page => connectParams({
    prefix, csrf: csrfToken, page,
    tab: {usage_domain: tabStorage.getItem(usageKey), rail_project: tabStorage.getItem(railProjectKey)},
  }),
  hooks: {...colocatedHooks, FrameLink, ThemeSegment, HistoryButtons, LeaveGuard, Reconnect, Toast, LookStyle, RememberTab, PageSnap, ShortcutKeys, Ink, TopLayer, Comeback, Annotator, PushAside, ThreadScroll, Trees},
  sessionStorage: tabStorage,
  // Show all is theirs: a patch to a streaming reply keeps the fence open.
  // Keep viewport-gated animation play-state across morphdom updates.
  dom: {
    // A stream reset empties its list before any hook's beforeUpdate, so a
    // hook that keeps the reader's place measures it here.
    onPatchStart(container) {
      // A component that already left the page patches no container.
      if (container) window.dispatchEvent(new CustomEvent("ontic:patch", {detail: container}))
    },
    // A join draws first and brings LiveView's own recovery right after it.
    onPatchEnd() { setTimeout(putBack) },
    onBeforeElUpdated(from, to) {
      preserveRowSwipe(from, to)
      if (from.classList?.contains("md-code") && from.hasAttribute("data-all")) to.setAttribute("data-all", "")
      // What ThreadScroll says of the thread's rows. Without it for one moment, the Copy of every
      // older reply shows and fades out again. The hook itself moves both to another row.
      for (const kept of ["data-last-row", "data-newest-copy"])
        if (from.hasAttribute(kept)) to.setAttribute(kept, from.getAttribute(kept))
      // An update that comes before the answer to their tap leaves the preview of it, or the choice
      // before it lights up again beside the new one. With the answer the tapped one loads no more.
      if (from.hasAttribute("data-optimistic-checked") && from.parentElement.querySelector(":scope > .phx-click-loading"))
        for (const kept of ["data-optimistic-checked", "aria-checked"]) to.setAttribute(kept, from.getAttribute(kept))
      const animState = from.style?.getPropertyValue("--o-anim-state")
      if (animState) to.style.setProperty("--o-anim-state", animState)
      // A picture that was asked for again (.ArtifactThumb) keeps that address until the
      // server gives it another one.
      const given = from.dataset?.src
      if (given && given === to.getAttribute("src")) {
        to.dataset.src = given
        to.setAttribute("src", from.getAttribute("src"))
      }
    },
  },
})

if (prefix) inFrame(prefix, liveSocket, () => !leaveGuard?.dirty() || window.confirm(leaveGuard.question()))

// Files cross their own socket, opened on the first one, so a chunk is never
// compressed and never holds up the page's events (OnticWeb.Endpoint).
const uploadSocket = new Socket(prefix + "/live/uploads", {params: {_csrf_token: csrfToken}})
const pageChannel = liveSocket.channel.bind(liveSocket)
liveSocket.channel = (topic, params) => {
  if (!topic.startsWith("lvu:")) return pageChannel(topic, params)
  uploadSocket.connect()
  return uploadSocket.channel(topic, params)
}

// <16ms optimistic nav/tab highlight, optimistic controls (segmented, switch,
// tile switch, pressed toggles, filter chips) and smooth optimistic dismiss
// for immediate triage actions. Preview controls only on a LiveView push,
// so a cancelled click or a browser-only command leaves no preview behind.
const optimisticNavNodes = new Set()
let optimisticNavTimer = null
const clearOptimisticNav = () => {
  clearTimeout(optimisticNavTimer)
  optimisticNavTimer = null
  for (const el of optimisticNavNodes) {
    el.removeAttribute("data-optimistic-current")
    el.removeAttribute("data-optimistic-stale")
  }
  optimisticNavNodes.clear()
}

const RAIL_SCOPE = "#rail-frame, #rail-toolbar, #toolbar, #desktop-toolbar"
const NAV_SCOPE = `${RAIL_SCOPE}, #tabbar, #settings-nav, [role="tablist"], [data-tab-bar]`
const ACTIVE_LINK_SEL = 'a[aria-current]:not([aria-current="false"]), a[aria-selected="true"], a[data-state="current"], #toolbar-home.bg-ink'
const DISMISS_ACTIONS = new Set([
  "att_approve", "att_signoff", "att_deny", "att_dismiss", "att_settle",
  "att_snooze", "att_thumbs", "att_proposal", "att_remote",
  "archive_thread", "settle", "dismiss", "snooze",
])

function markOptimisticNav(link) {
  if (
    link.getAttribute("aria-current") === "page" ||
    link.getAttribute("aria-current") === "true" ||
    link.getAttribute("aria-selected") === "true" ||
    link.dataset.state === "current"
  ) return

  let roots = null
  const tablist = link.closest('[role="tablist"], [data-tab-bar]')
  if (tablist) {
    roots = [tablist]
  } else if (link.closest("#settings-nav")) {
    roots = [link.closest("#settings-nav")]
  } else if (link.closest("#tabbar")) {
    roots = [link.closest("#tabbar")]
  } else if (link.closest(RAIL_SCOPE)) {
    roots = [...document.querySelectorAll(RAIL_SCOPE)]
  } else if (link.classList.contains("current:before:bg-ink")) {
    const list = link.closest("ul, ol, [data-rows], #main")
    if (list) roots = [list]
  }
  if (!roots || !roots.length) return

  clearOptimisticNav()
  for (const container of roots) {
    for (const prev of container.querySelectorAll(ACTIVE_LINK_SEL)) {
      if (prev === link) continue
      prev.dataset.optimisticStale = "true"
      optimisticNavNodes.add(prev)
    }
  }
  link.dataset.optimisticCurrent = "true"
  optimisticNavNodes.add(link)
  optimisticNavTimer = setTimeout(clearOptimisticNav, 4000)
}

// A patch removes our marker and owns the new ARIA value. If LiveView
// skipped the control, undo only the latest preview, after the reply's patch.
const pendingControls = new WeakMap()
function previewControl(el, state, value, loadingComplete) {
  const marker = `data-optimistic-${state}`
  const aria = state === "checked" || state === "pressed" ? `aria-${state}` : null
  const prior = el.hasAttribute(marker) ? pendingControls.get(el) : null
  const original = prior?.original ?? (aria && el.getAttribute(aria))
  el.setAttribute(marker, String(value))
  if (aria) el.setAttribute(aria, String(value))
  if (!loadingComplete) return

  const pending = {original}
  pendingControls.set(el, pending)
  loadingComplete.then(() => requestAnimationFrame(() => {
    if (pendingControls.get(el) !== pending) return
    pendingControls.delete(el)
    if (!el.hasAttribute(marker)) return
    el.removeAttribute(marker)
    if (aria) el.setAttribute(aria, original)
  }))
}

function applyOptimisticControl(target, {event, eventType, loadingComplete}) {
  // The linked agent editor also pushes pick_permission.
  if (target.closest("[data-no-optimistic]") || event === "pick_permission") return

  if (eventType === "change") {
    const chip = target.closest("[data-filter-chip]:not([data-sort])")
    if (chip && target.matches('input[type="radio"]')) {
      previewControl(chip, "set", target.value !== "" && !target.matches(":first-child"), loadingComplete)
    }
    return
  }
  if (eventType !== "click") return

  if (target.matches('[data-optimistic-group] > [role="radio"][data-control]')) {
    // Focus arrives by broadcast after the empty click reply.
    const settle = event === "set_domain_focus" ? null : loadingComplete
    for (const option of target.parentElement.querySelectorAll(':scope > [role="radio"]')) {
      const checked = option === target
      if (!settle && option.getAttribute("aria-checked") === String(checked)) continue
      previewControl(option, "checked", checked, settle)
    }
    return
  }

  if (target.matches('button[role="switch"][data-control]')) {
    previewControl(target, "checked", target.getAttribute("aria-checked") !== "true", loadingComplete)
    return
  }

  if (target.matches("button[aria-pressed]:is([data-intent], [data-control])")) {
    // Only these groups have one choice. Worker status can also be cleared.
    const group = target.parentElement
    const single = group.matches('[role="group"]') && (
      group.matches("#library-kinds, #artifacts-filter, #artifact-versions, #workers-stats") ||
      event === "filter_harness"
    )
    const next = target.getAttribute("aria-pressed") !== "true"
    if (single) {
      const selected = next || event !== "pick_status"
      for (const option of group.querySelectorAll(":scope > button[aria-pressed]")) {
        previewControl(option, "pressed", option === target && selected, loadingComplete)
      }
    } else {
      previewControl(target, "pressed", next, loadingComplete)
    }
  }

  const attr = target.getAttribute("data-optimistic-dismiss")
  if (attr !== null || DISMISS_ACTIONS.has(event)) {
    const row = attr && attr !== "true"
      ? document.querySelector(attr)
      : target.closest("[data-optimistic-dismiss-target], [id^='object-'], [id^='waiting-row-'], [data-att-object], [data-hold]")
    if (row) previewControl(row, "dismiss", true, loadingComplete)
  }
}

document.addEventListener("phx:push", ({target, detail}) => {
  if (target === detail.loadingElements[0]) applyOptimisticControl(target, detail)
})

document.addEventListener("click", event => {
  if (event.defaultPrevented || event.button !== 0) return
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return
  const link = event.target?.closest?.("a[data-phx-link]")
  if (link && (link.closest(NAV_SCOPE) || link.classList.contains("current:before:bg-ink"))) {
    markOptimisticNav(link)
  }
}, true)

// Sidebar Shift-Guard (ported from t3code): tracks [data-thread-row] offsetTop
// inside #rail-scroll across DOM mutations and suppresses stray
// pointer presses for 450ms ONLY on rows displaced >= 0.5x height by background
// updates, never blocking user-initiated moves or keyboard activation.
const SHIFT_GUARD_DELAY_MS = 450
const SHIFT_GUARD_OWN_INPUT_MS = 500
const SHIFT_GUARD_FOLLOW_UPS = ["click", "auxclick", "dblclick", "contextmenu"]
const SHIFT_GUARD_ROW_SEL = "[data-thread-row], a[id^='thread-row-'], a[id^='peer-thread-']"

function shiftEditsText(event) {
  const target = event.target
  const editable =
    target instanceof HTMLElement &&
    (target.isContentEditable || target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement)
  return editable && event.key !== "Enter" && !event.ctrlKey && !event.metaKey && !event.altKey
}

function offsetTopIn(row, container) {
  let top = 0
  let node = row
  while (node && node !== container) {
    top += node.offsetTop
    const parent = node.offsetParent
    if (!parent || !container.contains(parent)) {
      if (parent === container.offsetParent) top -= container.offsetTop
      break
    }
    node = parent
  }
  return top
}

function createRailShiftGuard() {
  const tops = new WeakMap()
  const movedAt = new Map()
  let lastInputAt = Number.NEGATIVE_INFINITY
  const heldDrops = new Set()
  let pressDropped = false
  let releasedDrop = null

  const containers = () =>
    [document.getElementById("rail-scroll")].filter(Boolean)

  const rowOf = target => {
    if (!(target instanceof Element)) return null
    // A row's action buttons sit beside its link and move with it.
    const row = target.closest(SHIFT_GUARD_ROW_SEL) || target.closest(".o-triage-row")?.querySelector(SHIFT_GUARD_ROW_SEL)
    return row?.closest("#rail-scroll") ? row : null
  }

  const keyOf = row => row.id || row

  const swallow = event => {
    event.preventDefault()
    event.stopImmediatePropagation()
  }

  const readContainer = container => {
    const next = new Map()
    for (const row of container.querySelectorAll(SHIFT_GUARD_ROW_SEL)) {
      if (row.offsetHeight > 0) next.set(keyOf(row), {top: offsetTopIn(row, container), height: row.offsetHeight})
    }
    return next
  }

  const sync = () => {
    const now = performance.now()
    for (const container of containers()) {
      const prev = tops.get(container)
      const next = readContainer(container)
      const ownMove = !prev || prev.size === 0 || now - lastInputAt < SHIFT_GUARD_OWN_INPUT_MS
      if (prev) {
        for (const [key, {top, height}] of next) {
          const prior = prev.get(key)
          if (!prior || prior.top === top) continue
          if (Math.abs(top - prior.top) * 2 < height) continue
          if (ownMove) movedAt.delete(key)
          else movedAt.set(key, now)
        }
      }
      tops.set(container, next)
    }
  }

  const onPointerDown = event => {
    heldDrops.delete(event.pointerId)
    if (releasedDrop === event.pointerId) releasedDrop = null
    const now = performance.now()
    const row = rowOf(event.target)
    const moved = row ? movedAt.get(keyOf(row)) : undefined
    if (moved !== undefined && now - moved < SHIFT_GUARD_DELAY_MS) {
      heldDrops.add(event.pointerId)
      pressDropped = true
      swallow(event)
      return
    }
    pressDropped = false
    lastInputAt = now
  }

  const onPointerUp = event => {
    const dropped = heldDrops.delete(event.pointerId)
    releasedDrop = dropped ? event.pointerId : null
    pressDropped = dropped
    if (dropped) {
      if (rowOf(event.target)) swallow(event)
      return
    }
    lastInputAt = performance.now()
  }

  const onPointerCancel = event => { heldDrops.delete(event.pointerId) }

  const onKeyDown = event => {
    pressDropped = false
    if (!shiftEditsText(event)) lastInputAt = performance.now()
  }

  const onWheel = event => {
    if (event.target instanceof Element && event.target.closest("#rail-scroll")) {
      lastInputAt = performance.now()
    }
  }

  const onFollowUp = event => {
    // Keyboard activation clicks carry detail === 0; never block keyboard navigation.
    if (event.type === "click" && event.detail === 0) return
    const dropped =
      event instanceof PointerEvent && event.pointerId >= 0
        ? heldDrops.has(event.pointerId) || releasedDrop === event.pointerId
        : pressDropped
    if (dropped && rowOf(event.target)) swallow(event)
  }

  window.addEventListener("pointerdown", onPointerDown, true)
  window.addEventListener("pointerup", onPointerUp, true)
  window.addEventListener("pointercancel", onPointerCancel, true)
  window.addEventListener("keydown", onKeyDown, true)
  window.addEventListener("wheel", onWheel, {capture: true, passive: true})
  for (const type of SHIFT_GUARD_FOLLOW_UPS) window.addEventListener(type, onFollowUp, true)

  let frame = null
  const queueSync = () => {
    if (frame) return
    frame = requestAnimationFrame(() => { frame = null; sync() })
  }

  const observer = new MutationObserver(records => {
    for (const record of records) {
      const target = record.target instanceof Element ? record.target : record.target?.parentElement
      if (target?.closest?.("#rail-frame, #rail-scroll")) {
        queueSync()
        return
      }
    }
  })

  if (document.body) observer.observe(document.body, {childList: true, subtree: true})
  window.addEventListener("phx:navigate", () => { movedAt.clear(); queueSync() })
  queueSync()
}

// Viewport-gated infinite CSS animations: pause .o-live-dot and .animate-spin-slow
// when scrolled off-screen or when the tab/window is hidden.
function observeVisibleAnimations() {
  const SELECTOR = ".o-live-dot, .animate-spin-slow"
  const watched = new Map()
  const syncElement = (el, intersecting) => {
    const running = intersecting && !document.hidden && !reducedMotion()
    const state = running ? "running" : "paused"
    if (el.style.getPropertyValue("--o-anim-state") !== state) {
      el.style.setProperty("--o-anim-state", state)
    }
  }
  const syncAll = () => {
    if (document.hidden) root.dataset.pageHidden = "true"
    else delete root.dataset.pageHidden
    for (const [el, state] of watched) {
      if (!el.isConnected) {
        watched.delete(el)
        io?.unobserve(el)
        continue
      }
      syncElement(el, state.intersecting)
    }
  }

  const io = typeof IntersectionObserver === "function"
    ? new IntersectionObserver(entries => {
        for (const entry of entries) {
          const rec = watched.get(entry.target)
          if (!rec) continue
          rec.intersecting = entry.isIntersecting
          syncElement(entry.target, entry.isIntersecting)
        }
      })
    : null

  const watch = el => {
    if (!(el instanceof Element) || watched.has(el)) return
    const rec = {intersecting: !io}
    watched.set(el, rec)
    if (io) {
      el.style.setProperty("--o-anim-state", "paused")
      io.observe(el)
    } else {
      syncElement(el, true)
    }
  }

  const unwatch = el => {
    if (!(el instanceof Element) || !watched.has(el)) return
    watched.delete(el)
    io?.unobserve(el)
  }

  const scan = (node, fn) => {
    if (!(node instanceof Element)) return
    if (node.matches(SELECTOR)) fn(node)
    node.querySelectorAll(SELECTOR).forEach(fn)
  }

  document.querySelectorAll(SELECTOR).forEach(watch)
  if (document.body) {
    new MutationObserver(records => {
      for (const record of records) {
        for (const node of record.removedNodes) scan(node, unwatch)
        for (const node of record.addedNodes) scan(node, watch)
      }
    }).observe(document.body, {childList: true, subtree: true})
  }
  document.addEventListener("visibilitychange", syncAll)
  matchMedia("(prefers-reduced-motion: reduce)").addEventListener("change", syncAll)
  syncAll()
}

// The progress bar shows for navigations longer than 120 ms so slow routes
// give prompt progress feedback without flashing on fast switches. On touch
// it waits 400 ms, so an in-app navigation that lands reads as native, with
// no line flashing under the status bar. LiveView also starts a page load
// when the socket drops (kind "error"); that is the reconnect banner's to
// tell, after its grace.
topbar.config({barColors: {0: token("ink-2") || "currentColor"}, shadowColor: "transparent"})
window.addEventListener("phx:page-loading-start", ({detail}) => {
  if (detail?.kind !== "error") topbar.show(coarse.matches ? 400 : 120)
})
// iOS applies :active (a row's pressed fill) only when the page listens to
// touches.
document.addEventListener("touchstart", () => {}, {passive: true})
window.addEventListener("phx:page-loading-stop", _info => {
  topbar.hide()
  clearOptimisticNav()
})
window.addEventListener("phx:navigate", clearOptimisticNav)

initTouchGestures()
initRowSwipe()
initThreadTouch()

// connect if there are any LiveViews on the page
liveSocket.connect()
observeCode()
createRailShiftGuard()
observeVisibleAnimations()

// A long-lived window (such as Ontic.app) reconnects over the WebSocket after
// a deploy without reloading <head>. When the server sees static_changed?,
// reload once no form or composer holds a draft so fresh HTML never runs
// against yesterday's stylesheet or hooks.
let pendingStaticReload = false
// A reconnect patch can remove upload markers before static:changed fires.
// Keep the interrupted draft protected until a send or a change of thread.
let interruptedDraft = null
const hasAttachments = form => {
  if (form.querySelector("[data-draft-image], [data-chip], [data-uploading-image], [data-uploading-file]")) return true
  // Before an entry renders, image decoding, allow_files and upload
  // validation can each hold the only copy of a selection.
  if (liveSocket.main?.getHook(form)?.preparingImages || form.matches(".phx-hook-loading")) return true
  const upload = document.getElementById("composer-image-upload")
  return !!upload?.querySelector('.phx-change-loading, [data-phx-active-refs]:not([data-phx-active-refs=""])')
}
const canReloadCleanly = () => {
  if (leaveGuard?.dirty() || typedTextOpen()) return false
  const form = document.getElementById("composer")
  if (!form) return true
  if (form.querySelector("#composer-input")?.value.trim() || hasAttachments(form)) return false
  const thread = form.dataset.thread
  if (interruptedDraft && thread === interruptedDraft.thread) return false
  // The composer restores saved chips asynchronously after reconnect.
  return !thread || !readDraft("ontic:chips:" + thread)?.length
}
window.addEventListener("phx:composer:sent", ({detail}) => {
  // Its id follows each edit until it is sent.
  if (interruptedDraft?.draft?.id && detail.message_id === interruptedDraft.draft.id) interruptedDraft = null
})
window.addEventListener("phx:static:changed", () => {
  if (canReloadCleanly()) {
    window.location.reload()
  } else {
    pendingStaticReload = true
  }
})
window.addEventListener("phx:navigate", () => {
  if (interruptedDraft && document.getElementById("composer")?.dataset.thread !== interruptedDraft.thread) interruptedDraft = null
  if (pendingStaticReload && canReloadCleanly()) window.location.reload()
})

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}
