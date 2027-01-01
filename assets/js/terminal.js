// The terminal, a bundle of its own: no page names it, and a terminal that opens loads
// it with terminal.css beside it. app.js never imports this file or xterm.js
// (test/ontic_web/terminal_bundle_test.exs).
import "../vendor/xterm/xterm.css"
import {Terminal} from "../vendor/xterm/xterm.mjs"
import {FitAddon} from "../vendor/xterm/addon-fit.mjs"
import {WebLinksAddon} from "../vendor/xterm/addon-web-links.mjs"

// OnticWeb.TerminalSocket closes with this when the program ended. After anything else it tries again
// with a new token: on a slow line that can be too old, and the way to a program can break while it runs.
const ENDED = 4410
// A page that says nothing for 60 seconds is cut off. The open one of a linked machine
// asks more often, and the answer says how long the way there and back took.
const PING_MS = 25_000, ROUND_MS = 5_000, SETTLED_MS = 120, TRIES_MS = [250, 1_000, 3_000, 10_000]
// A line that stood this long was good, so the next break starts again with a quick try.
const STEADY_MS = 10_000
// A finger that went this far moves the lines, and taps no more.
const SLOP = 8
// The speed of a flick is that of its last moments. It loses 0.2 percent a millisecond, and ends below
// a line in a quarter of a second.
const FLICK_MS = 100, SLOWER = 0.998, STOPS = 0.004
// One frame of input is at most 256 KiB.
const MOST_INPUT = 256 * 1024

// iOS turns what they type into a printer's signs, which no shell reads as meant. By the time it
// makes a dash of two hyphens or dots of three, all but the last went out already.
const PLAIN = {"‘": "'", "’": "'", "“": '"', "”": '"', "–": "-", "—": "-", "…": "."}
const ARROWS = {up: "A", down: "B", right: "C", left: "D"}

// What a program prints can hold any address, so a link opens http and https only, with no way back here.
const follow = (_event, address) => {
  if (/^https?:\/\//i.test(address)) window.open(address, "_blank", "noopener,noreferrer")
}

// xterm.js takes colors and no CSS variables. The bright ones are the same six, since each holds
// its contrast on the ground already (Ontic.Look.Pairs).
const look = () => {
  const css = getComputedStyle(document.documentElement), of = name => css.getPropertyValue("--o-" + name).trim()
  const six = Object.fromEntries(["red", "green", "yellow", "blue", "magenta", "cyan"].flatMap(name => {
    const color = of("term-" + name)
    return [[name, color], ["bright" + name[0].toUpperCase() + name.slice(1), color]]
  }))
  return {
    ...six, background: of("shelf"), foreground: of("ink"), cursor: of("ink"), cursorAccent: of("shelf"),
    black: of("ink-2"), brightBlack: of("graphite"), white: of("ink-2"), brightWhite: of("ink"),
    selectionBackground: of("line-strong"),
  }
}

// What stands at the prompt after these keys: some send the line or clear it, some take from it.
const left = (typed, keys) => [...keys].reduce((line, key) =>
  /[\r\x03\x04\x15]/.test(key) ? "" : /[\b\x7f]/.test(key) ? [...line].slice(0, -1).join("")
    : key === "\x17" ? line.replace(/\S*\s*$/, "") : key < " " ? line : line + key, typed)

// One terminal in `host`. `token` answers `{token, url, far}` for each try, or `{ended}`. `tell` hears `state`, `size`,
// `line` (`on`, and `tired` after some tries in vain) and `closed` when the program ended.
class View {
  constructor(host, {token, phone, tell}) {
    Object.assign(this, {host, token, phone, tell, tries: 0, told: {}, facts: {}, typed: "", size: null, shown: false})
    const css = getComputedStyle(document.documentElement)
    this.term = new Terminal({
      lineHeight: 1,
      minimumContrastRatio: 4.5,
      fontFamily: css.getPropertyValue("--o-font-mono").trim() || "monospace",
      fontSize: parseFloat(css.getPropertyValue("--o-fs-caption")) || 12,
      scrollback: 5_000,
      theme: look(),
      linkHandler: {activate: follow},
      macOptionClickForcesSelection: true,
    })
    this.fitting = new FitAddon()
    this.term.loadAddon(this.fitting)
    this.term.loadAddon(new WebLinksAddon(follow))
    this.term.open(host)
    // xterm.js 6.0 draws no cursor before a first focus, and an agent's terminal may never have one.
    this.term._core.coreService.isCursorInitialized = true
    this.field = this.term.textarea
    for (const [name, value] of [["autocorrect", "off"], ["autocapitalize", "off"], ["spellcheck", "false"]]) this.field.setAttribute(name, value)

    this.term.onData(text => this.type(text))
    this.term.onBinary(text => this.bytes(Uint8Array.from(text, c => c.charCodeAt(0))))
    // The backend brackets a paste when the program asked for that.
    host.addEventListener("paste", e => {
      e.preventDefault()
      e.stopImmediatePropagation()
      this.paste(e.clipboardData?.getData("text/plain") || "")
    }, true)
    this.field.addEventListener("focus", () => this.ask())
    this.finger()
    this.room = new ResizeObserver(() => this.settle())
    this.room.observe(host)
    this.connect()
  }

  // ## The line

  // Also at once when they ask for it.
  async connect() {
    clearTimeout(this.retry)
    if (this.trying || this.socket || this.over) return
    this.trying = true
    const {token, url, far, ended} = await this.token().catch(() => ({}))
    this.trying = false
    if (this.gone) return
    if (ended) return this.end()
    if (!token) return this.again()
    const socket = this.socket = new WebSocket(url + "?" + new URLSearchParams({token}))
    this.far = far
    socket.binaryType = "arraybuffer"
    socket.onmessage = ({data}) => typeof data === "string" ? this.hear(JSON.parse(data)) : this.draw(new Uint8Array(data))
    socket.onclose = ({code}) => {
      if (this.socket !== socket) return
      clearInterval(this.ping)
      clearInterval(this.rounds)
      clearTimeout(this.steady)
      this.socket = null
      if (!this.gone) code === ENDED ? this.end() : this.again()
    }
    socket.onopen = () => {
      this.ping = setInterval(() => this.say({type: "ping"}), PING_MS)
      if (far) this.rounds = setInterval(() => this.round(), ROUND_MS)
    }
  }

  round() { if (this.shown && !document.hidden) this.say({type: "ping", at: performance.now()}) }

  end() {
    this.over = this.field.disabled = true
    this.tell("closed", {})
  }

  again() {
    this.tell("line", {on: false, tired: this.tries >= 3})
    this.retry = setTimeout(() => this.connect(), TRIES_MS[Math.min(this.tries++, TRIES_MS.length - 1)])
  }

  hear(message) {
    switch (message.type) {
      case "seed_start":
        this.told = {}
        this.term.reset()
        return this.take(message.cols, message.rows, this.owner)
      case "seed_end":
        clearTimeout(this.steady)
        this.steady = setTimeout(() => { this.tries = 0 }, STEADY_MS)
        this.tell("line", {on: true})
        if (this.far) this.round()
        // What waits beside it, and an owner at its keyboard, come right after. Silence says neither.
        clearTimeout(this.quiet)
        this.quiet = setTimeout(() => {
          if (!this.told.staged) this.tell("staged", {staged: null})
          if (!this.told.keyboard) this.tell("keyboard", {who: "agent"})
        }, 500)
        return this.settle()
      case "size":
        return this.take(message.cols, message.rows, message.owner)
      case "pong":
        return this.tell("round", {ms: Math.max(1, Math.round(performance.now() - message.at))})
      case "state":
        // A program that starts or ends leaves nothing of theirs at the prompt.
        if (message.idle !== this.facts?.idle) this.begun("")
        this.facts = message
        this.tell("state", message)
        return this.settle()
      case "staged":
      case "keyboard":
        this.told[message.type] = true
        return this.tell(message.type, message)
    }
  }

  draw(bytes) {
    const socket = this.socket
    this.term.write(bytes, () => { if (socket === this.socket) this.say({type: "ack", bytes: bytes.length}) })
  }

  say(message) { if (this.socket?.readyState === WebSocket.OPEN) this.socket.send(JSON.stringify(message)) }

  bytes(bytes) {
    if (this.socket?.readyState !== WebSocket.OPEN) return
    for (let at = 0; at < bytes.length; at += MOST_INPUT) this.socket.send(bytes.subarray(at, at + MOST_INPUT))
  }

  type(text) {
    // An escape sequence is a key that moves, or the mouse.
    if (!text.startsWith("\x1b")) this.begun(left(this.typed, text))
    if (this.phone) text = text.replace(/[‘’“”–—…]/g, sign => PLAIN[sign])
    if (this.ctrl && text.length === 1) {
      text = text === "?" ? "\x7f" : String.fromCharCode(text.toUpperCase().charCodeAt(0) & 31)
      this.hold(false)
    }
    this.bytes(new TextEncoder().encode(text))
  }

  // A key of the phone's bar. Ctrl holds until the next key.
  press(name) {
    if (name === "ctrl") return this.hold(!this.ctrl)
    const ctrl = this.ctrl, arrow = ARROWS[name]
    this.hold(false)
    const start = ctrl ? "\x1b[1;5" : this.term.modes.applicationCursorKeysMode ? "\x1bO" : "\x1b["
    this.term.input(arrow ? start + arrow : name === "esc" ? "\x1b" : "\t")
  }

  hold(on) {
    this.ctrl = on
    this.tell("ctrl", {on})
  }

  paste(text) {
    if (!text) return
    this.begun(this.typed + text)
    this.say({type: "paste", text})
  }

  // Whether something of theirs stands at the prompt. A command of the agent would run with it.
  // While a program runs, the keys are for it.
  begun(typed) {
    this.typed = this.facts?.idle === false ? "" : typed
    this.tell("unsent", {on: this.typed !== ""})
  }

  // ## Two at one keyboard

  answer(id, answer) { this.say({type: "answer", id, answer}) }
  takeOver() { this.say({type: "take_over"}) }
  handBack() { this.say({type: "hand_back"}) }

  // xterm.js 6.0 moves nothing under a finger and takes no keyboard at a tap. Lines go up and down,
  // a wide screen also sideways. A program that fills the screen, or wants the mouse, gets a wheel.
  finger() {
    let at = null
    const on = (name, act) => this.host.addEventListener(name, act, {capture: true, passive: true})
    on("touchstart", ({touches}) => {
      cancelAnimationFrame(this.rolling)
      at = touches.length === 1 ? {x: touches[0].clientX, y: touches[0].clientY, rest: 0, moved: false, way: []} : null
    })
    on("touchmove", ({touches: [touch], timeStamp}) => {
      if (!at) return
      const {clientX: x, clientY: y} = touch
      if (!at.moved && Math.hypot(x - at.x, y - at.y) < SLOP) return
      at.moved = true
      this.host.scrollLeft += at.x - x
      const row = this.term.element.querySelector(".xterm-screen").clientHeight / this.term.rows || 1
      const way = at.rest + (at.y - y) / row, lines = Math.trunc(way)
      // Where it was in its last moments says how fast it left.
      at.way = [...at.way.filter(([, then]) => timeStamp - then < FLICK_MS), [y / row, timeStamp]]
      Object.assign(at, {x, y, rest: way - lines})
      if (!lines) return
      if (this.plain()) return this.term.scrollLines(lines)
      this.term.element.dispatchEvent(new WheelEvent("wheel", {deltaY: lines, deltaMode: 1, clientX: x, clientY: y, bubbles: true, cancelable: true}))
    })
    on("touchend", ({timeStamp}) => {
      if (at && !at.moved) this.focus()
      // A finger that rests before it lifts leaves the lines where they are.
      const way = at?.way.filter(([, then]) => timeStamp - then < FLICK_MS) || []
      if (way.length > 1 && this.plain()) {
        const [[from, then], [to, now]] = [way[0], way.at(-1)]
        this.roll((from - to) / Math.max(1, now - then))
      }
      at = null
    })
    on("touchcancel", () => { at = null })
  }

  plain() { return this.term.buffer.active.type === "normal" && this.term.modes.mouseTrackingMode === "none" }

  // The lines run on and slow down, as a list does. `speed` is in lines a millisecond.
  roll(speed) {
    if (matchMedia("(prefers-reduced-motion: reduce)").matches) return
    let last = performance.now(), rest = 0
    const step = now => {
      const ms = Math.min(now - last, 50), way = rest + speed * ms, lines = Math.trunc(way)
      last = now
      rest = way - lines
      speed *= SLOWER ** ms
      if (lines) this.term.scrollLines(lines)
      if (Math.abs(speed) > STOPS) this.rolling = requestAnimationFrame(step)
    }
    if (Math.abs(speed) > STOPS) this.rolling = requestAnimationFrame(step)
  }

  // ## The size
  //
  // A native app that owns it decides, until they ask for it here. Else the desktop page they were
  // in last does. A phone decides where nobody else watches, and has its rows follow its keyboard.

  take(cols, rows, owner) {
    Object.assign(this, {size: {cols, rows}, owner})
    if (cols !== this.term.cols || rows !== this.term.rows) this.term.resize(cols, rows)
    const fits = this.fitting.proposeDimensions()
    this.tell("size", {cols, rows, owner, wider: !!fits && cols > fits.cols, ours: this.ours()})
  }

  ours() { return !!this.asked && this.size?.cols === this.asked.cols && this.size?.rows === this.asked.rows }

  settle() {
    clearTimeout(this.settling)
    this.settling = setTimeout(() => {
      if (this.gone || !this.shown || !this.size) return
      const alone = this.facts.viewers === 1, mine = this.asked && this.ours()
      if (this.phone ? alone : alone || mine || document.activeElement === this.field) this.ask()
      else this.take(this.size.cols, this.size.rows, this.owner)
    }, SETTLED_MS)
  }

  ask(mode = "request") {
    if (mode === "request" && (this.owner === "other" || (this.phone && this.facts.viewers > 1))) return
    const fits = this.fitting.proposeDimensions()
    if (!fits || !this.shown) return
    const {cols, rows} = this.asked = {cols: Math.min(fits.cols, 1_000), rows: Math.min(fits.rows, 1_000)}
    if (mode === "request" && cols === this.size?.cols && rows === this.size?.rows) return
    this.say({type: "resize", cols, rows, mode})
  }

  // ## For the page

  show(on) {
    this.shown = on
    if (on) this.settle()
  }

  focus() { this.term.focus() }
  paint() { this.term.options.theme = look() }
  clear() { this.term.clear() }

  // The last lines as they read, with what was wrapped joined.
  text(most = 200) {
    const buffer = this.term.buffer.active, lines = []
    for (let y = Math.max(0, buffer.length - most); y < buffer.length; y++) {
      const line = buffer.getLine(y), text = line.translateToString(true)
      line.isWrapped && lines.length ? lines[lines.length - 1] += text : lines.push(text)
    }
    return lines.join("\n").trimEnd()
  }

  close() {
    this.gone = true
    clearTimeout(this.retry)
    clearTimeout(this.steady)
    clearTimeout(this.quiet)
    cancelAnimationFrame(this.rolling)
    clearTimeout(this.settling)
    clearInterval(this.ping)
    clearInterval(this.rounds)
    this.room.disconnect()
    this.socket?.close()
    this.term.dispose()
  }
}

window.OnticTerminal = {open: (host, options) => new View(host, options)}
