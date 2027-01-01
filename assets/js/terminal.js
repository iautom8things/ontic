// The terminal, a bundle of its own: no page names it, and a terminal that opens loads
// it with terminal.css beside it. app.js never imports this file or xterm.js
// (test/ontic_web/terminal_bundle_test.exs).
import "../vendor/xterm/xterm.css"
import {Terminal} from "../vendor/xterm/xterm.mjs"
import {FitAddon} from "../vendor/xterm/addon-fit.mjs"
import {WebLinksAddon} from "../vendor/xterm/addon-web-links.mjs"

// What OnticWeb.TerminalSocket closes with. Only after SLOW, or a line that broke, is another try worth it.
const ENDED = 4410, GONE = 4404, REFUSED = 4401, UNKNOWN = 4400
const LAST = [ENDED, GONE, REFUSED, UNKNOWN]
// A page that says nothing for 60 seconds is cut off.
const PING_MS = 25_000, SETTLED_MS = 120, TRIES_MS = [250, 1_000, 3_000, 10_000]
// One frame of input is at most 256 KiB.
const MOST_INPUT = 256 * 1024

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

// One terminal in `host`. `token` answers a new token for each try. `tell` hears `state`, `size`,
// `line` (whether the socket is there) and `closed` with the code.
class View {
  constructor(host, {url, token, phone, tell}) {
    Object.assign(this, {host, url, token, phone, tell, tries: 0, facts: {}, size: null, shown: false})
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

    this.term.onData(text => this.bytes(new TextEncoder().encode(text)))
    this.term.onBinary(text => this.bytes(Uint8Array.from(text, c => c.charCodeAt(0))))
    // The backend brackets a paste when the program asked for that.
    host.addEventListener("paste", e => {
      e.preventDefault()
      e.stopImmediatePropagation()
      this.paste(e.clipboardData?.getData("text/plain") || "")
    }, true)
    this.field.addEventListener("focus", () => this.ask())
    this.room = new ResizeObserver(() => this.settle())
    this.room.observe(host)
    this.connect()
  }

  // ## The line

  async connect() {
    const token = await this.token().catch(() => null)
    if (this.gone) return
    if (!token) return this.again()
    const socket = this.socket = new WebSocket(this.url + "?" + new URLSearchParams({token, vsn: "2.0.0"}))
    socket.binaryType = "arraybuffer"
    socket.onmessage = ({data}) => typeof data === "string" ? this.hear(JSON.parse(data)) : this.draw(new Uint8Array(data))
    socket.onclose = ({code}) => {
      if (this.socket !== socket) return
      clearInterval(this.ping)
      this.socket = null
      if (this.gone) return
      if (!LAST.includes(code)) return this.again()
      this.over = code
      this.field.disabled = true
      this.tell("closed", {code, ended: code === ENDED})
    }
    socket.onopen = () => { this.ping = setInterval(() => this.say({type: "ping"}), PING_MS) }
  }

  again() {
    this.tell("line", {on: false})
    this.retry = setTimeout(() => this.connect(), TRIES_MS[Math.min(this.tries++, TRIES_MS.length - 1)])
  }

  hear(message) {
    switch (message.type) {
      case "seed_start":
        this.term.reset()
        return this.take(message.cols, message.rows, this.owner)
      case "seed_end":
        this.tries = 0
        this.tell("line", {on: true})
        return this.settle()
      case "size":
        return this.take(message.cols, message.rows, message.owner)
      case "state":
        this.facts = message
        this.tell("state", message)
        return this.settle()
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

  paste(text) { if (text) this.say({type: "paste", text}) }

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
    clearTimeout(this.settling)
    clearInterval(this.ping)
    this.room.disconnect()
    this.socket?.close()
    this.term.dispose()
  }
}

window.OnticTerminal = {open: (host, options) => new View(host, options)}
